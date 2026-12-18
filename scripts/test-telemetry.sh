#!/usr/bin/env bash
set -euo pipefail

test_compose=(docker compose -p cc-telemetry-test -f tests/compose.yml)
tmp_dir=""
query_start=""
tokens_cache_dashboard_path="${TOKENS_CACHE_DASHBOARD_PATH:-grafana/provisioning/dashboards/agent-comparison/tokens-cache.json}"
investigation_dashboard_path="${INVESTIGATION_DASHBOARD_PATH:-grafana/provisioning/dashboards/agent-comparison/investigation-editing.json}"
autonomy_dashboard_path="${AUTONOMY_DASHBOARD_PATH:-grafana/provisioning/dashboards/agent-comparison/autonomy-reliability.json}"
session_comparison_dashboard_path="${SESSION_COMPARISON_DASHBOARD_PATH:-grafana/provisioning/dashboards/agent-comparison/session-comparison.json}"
telemetry_health_dashboard_path="${TELEMETRY_HEALTH_DASHBOARD_PATH:-grafana/provisioning/dashboards/agent-comparison/telemetry-health.json}"
legacy_tools_dashboard_path="${LEGACY_TOOLS_DASHBOARD_PATH:-grafana/provisioning/dashboards/json/tools-activity.json}"
grafana_test_container="cc-telemetry-test-grafana"
prometheus_test_container="cc-telemetry-test-prometheus"
privacy_loki_test_container="cc-telemetry-test-privacy-loki"
tokens_cache_query_start=""
tokens_cache_query_end=""

cleanup() {
  docker rm -f "$grafana_test_container" >/dev/null 2>&1 || true
  docker rm -f "$prometheus_test_container" >/dev/null 2>&1 || true
  docker rm -f "$privacy_loki_test_container" >/dev/null 2>&1 || true
  "${test_compose[@]}" down -v --remove-orphans >/dev/null 2>&1 || true
  if [[ -n "$tmp_dir" ]]; then
    rm -rf "$tmp_dir"
  fi
}

show_diagnostics() {
  local wait_seconds="${1:-30}"

  printf 'テレメトリfixtureの取り込みが%s秒以内に完了しませんでした。\n' \
    "$wait_seconds" >&2
  "${test_compose[@]}" logs >&2 || true
}

trap cleanup EXIT
cleanup
tmp_dir="$(mktemp -d)"

render_fixture() {
  local source_file=$1
  local rendered_file=$2
  local now_seconds
  now_seconds="$(date +%s)"
  jq \
    --arg now "${now_seconds}000000000" \
    --arg minus_30s "$((now_seconds - 30))000000000" \
    --arg minus_20s "$((now_seconds - 20))000000000" \
    --arg minus_15s "$((now_seconds - 15))000000000" \
    --arg minus_12s "$((now_seconds - 12))000000000" \
    --arg minus_10s "$((now_seconds - 10))000000000" \
    --arg minus_9s "$((now_seconds - 9))000000000" \
    --arg minus_8s "$((now_seconds - 8))000000000" \
    --arg minus_7s "$((now_seconds - 7))000000000" \
    --arg minus_6s "$((now_seconds - 6))000000000" \
    --arg minus_5s "$((now_seconds - 5))000000000" \
    --arg minus_4s "$((now_seconds - 4))000000000" '
      walk(
        if type != "string" then .
        elif . == "__TIME_UNIX_NANO__" then $now
        elif . == "__TIME_MINUS_30S__" then $minus_30s
        elif . == "__TIME_MINUS_20S__" then $minus_20s
        elif . == "__TIME_MINUS_15S__" then $minus_15s
        elif . == "__TIME_MINUS_12S__" then $minus_12s
        elif . == "__TIME_MINUS_10S__" then $minus_10s
        elif . == "__TIME_MINUS_9S__" then $minus_9s
        elif . == "__TIME_MINUS_8S__" then $minus_8s
        elif . == "__TIME_MINUS_7S__" then $minus_7s
        elif . == "__TIME_MINUS_6S__" then $minus_6s
        elif . == "__TIME_MINUS_5S__" then $minus_5s
        elif . == "__TIME_MINUS_4S__" then $minus_4s
        else .
        end
      )
      | .resourceLogs[]?.scopeLogs[]?.logRecords |= sort_by(.timeUnixNano | tonumber)
    ' \
    "$source_file" >"$rendered_file"
}

render_tokens_cache_runtime_fixture() {
  local source_file=$1
  local rendered_file=$2
  local now_seconds

  now_seconds="$(date +%s)"
  tokens_cache_query_start="$((now_seconds - 21600))000000000"
  tokens_cache_query_end="$((now_seconds + 60))000000000"

  jq \
    --arg minus_5h "$((now_seconds - 18000))000000000" \
    --arg minus_2h "$((now_seconds - 7200))000000000" \
    --arg minus_90m "$((now_seconds - 5400))000000000" \
    --arg minus_80m "$((now_seconds - 4800))000000000" \
    --arg minus_75m "$((now_seconds - 4500))000000000" \
    --arg minus_70m "$((now_seconds - 4200))000000000" \
    --arg minus_45m "$((now_seconds - 2700))000000000" \
    --arg minus_40m "$((now_seconds - 2400))000000000" \
    --arg minus_35m "$((now_seconds - 2100))000000000" \
    --arg minus_30m "$((now_seconds - 1800))000000000" '
      walk(
        if type != "string" then .
        elif . == "__TIME_MINUS_5H__" then $minus_5h
        elif . == "__TIME_MINUS_2H__" then $minus_2h
        elif . == "__TIME_MINUS_90M__" then $minus_90m
        elif . == "__TIME_MINUS_80M__" then $minus_80m
        elif . == "__TIME_MINUS_75M__" then $minus_75m
        elif . == "__TIME_MINUS_70M__" then $minus_70m
        elif . == "__TIME_MINUS_45M__" then $minus_45m
        elif . == "__TIME_MINUS_40M__" then $minus_40m
        elif . == "__TIME_MINUS_35M__" then $minus_35m
        elif . == "__TIME_MINUS_30M__" then $minus_30m
        else .
        end
      )
      | .resourceLogs[].scopeLogs[].logRecords |= sort_by(.timeUnixNano | tonumber)
    ' "$source_file" >"$rendered_file"
}

add_metric_boundary_attributes() {
  local source_file=$1
  local rendered_file=$2
  local agent=$3

  jq --arg agent "$agent" '
    def attr($key; $value): {"key": $key, "value": {"stringValue": $value}};
    def int_attr($key; $value): {"key": $key, "value": {"intValue": $value}};
    def bool_attr($key; $value): {"key": $key, "value": {"boolValue": $value}};
    def free_string_keys: ["session_id", "model", "skill_name", "agent_name"];
    def signature_cases: [
      {name: "sk", value: "sk-fixture123456789"},
      {name: "aws", value: "AKIA1234567890ABCDEF"},
      {name: "github", value: "ghp_12345678901234567890"},
      {name: "api_key", value: "api-key=fixture123456"},
      {name: "password", value: "password:fixture123456"},
      {name: "secret", value: "secret=fixture123456"},
      {name: "bearer", value: "Bearer fixture123456"},
      {name: "email", value: "metric-fixture@example.com"}
    ];
    def sensitive_attrs($scope): [
      attr("prompt"; ($scope + "_RAW_PROMPT_SHOULD_NOT_SURVIVE")),
      attr("tool.output"; ($scope + "_RAW_TOOL_OUTPUT_SHOULD_NOT_SURVIVE")),
      attr("tool.args"; ($scope + "_RAW_TOOL_ARGS_SHOULD_NOT_SURVIVE")),
      attr("tool.command"; ($scope + "_RAW_TOOL_COMMAND_SHOULD_NOT_SURVIVE")),
      attr("tool.patch"; ($scope + "_RAW_TOOL_PATCH_SHOULD_NOT_SURVIVE")),
      attr("authorization"; ("Bearer " + $scope + "_CREDENTIAL_SHOULD_NOT_SURVIVE")),
      attr("password"; ($scope + "_PASSWORD_SHOULD_NOT_SURVIVE")),
      attr("user"; ($scope + "_USER_SHOULD_NOT_SURVIVE")),
      attr("account"; ($scope + "_ACCOUNT_SHOULD_NOT_SURVIVE")),
      attr("opaque.secret"; ("sk-" + $scope + "12345678901234567890")),
      attr("opaque.path"; ("/Users/metric-fixture/" + $scope + "_ABSOLUTE_PATH_SHOULD_NOT_SURVIVE"))
    ];

    .resourceMetrics[].resource.attributes += (
      if $agent == "claude_code" then [
        attr("service.version"; "safe-service-version"),
        attr("safe.resource"; "safe-resource-label"),
        bool_attr("safe.enabled"; true),
        attr("agent"; "RESOURCE_RAW_AGENT_SHOULD_NOT_SURVIVE"),
        attr("client"; "RESOURCE_RAW_CLIENT_SHOULD_NOT_SURVIVE"),
        attr("session_id"; "CLAUDE_RESOURCE_EXACT_SESSION_SHOULD_NOT_SURVIVE"),
        attr("auth.session.id"; "CLAUDE_RESOURCE_NESTED_DOT_SESSION_SHOULD_NOT_SURVIVE"),
        attr("nested_session_id"; "CLAUDE_RESOURCE_NESTED_UNDERSCORE_SESSION_SHOULD_NOT_SURVIVE"),
        attr("SESSION_ID"; "CLAUDE_RESOURCE_UPPER_SESSION_SHOULD_NOT_SURVIVE"),
        attr("User.Email"; "RESOURCE_USER_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("user-email"; "RESOURCE_HYPHEN_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("auth.user.email"; "RESOURCE_NESTED_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("tenant.organization-id"; "RESOURCE_TENANT_ORG_SHOULD_NOT_SURVIVE"),
        attr("user_account_uuid"; "RESOURCE_ACCOUNT_UUID_SHOULD_NOT_SURVIVE"),
        attr("organization.id"; "RESOURCE_ORGANIZATION_ID_SHOULD_NOT_SURVIVE"),
        attr("model"; "CLAUDE_RESOURCE_MODEL_SHOULD_NOT_SURVIVE"),
        attr("workspace"; "CLAUDE_RESOURCE_WORKSPACE_SHOULD_NOT_SURVIVE"),
        attr("originator"; "CLAUDE_RESOURCE_ORIGINATOR_SHOULD_NOT_SURVIVE"),
        attr("session_source"; "CLAUDE_RESOURCE_SESSION_SOURCE_SHOULD_NOT_SURVIVE"),
        attr("workspace.path"; "/Users/metric-fixture/RESOURCE_PATH_SHOULD_NOT_SURVIVE"),
        attr("opaque.unix"; "/home/metric-fixture/RESOURCE_VALUE_PATH_SHOULD_NOT_SURVIVE"),
        attr("opaque.windows"; "C:\\Users\\metric-fixture\\RESOURCE_WINDOWS_PATH_SHOULD_NOT_SURVIVE")
      ] else [
        attr("safe.resource"; "safe-resource-label"),
        bool_attr("safe.enabled"; true),
        attr("agent"; "RESOURCE_RAW_AGENT_SHOULD_NOT_SURVIVE"),
        attr("client"; "RESOURCE_RAW_CLIENT_SHOULD_NOT_SURVIVE"),
        attr("session.id"; "CODEX_RESOURCE_SESSION_SHOULD_NOT_SURVIVE"),
        attr("model"; "CODEX_RESOURCE_MODEL_SHOULD_NOT_SURVIVE"),
        attr("workspace"; "CODEX_RESOURCE_WORKSPACE_SHOULD_NOT_SURVIVE"),
        attr("originator"; "codex_desktop"),
        attr("session_source"; "CODEX_RESOURCE_SESSION_SOURCE_SHOULD_NOT_SURVIVE"),
        attr("user_email"; "RESOURCE_USER_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("user-email"; "RESOURCE_HYPHEN_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("auth.user.email"; "RESOURCE_NESTED_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("tenant.organization-id"; "RESOURCE_TENANT_ORG_SHOULD_NOT_SURVIVE"),
        attr("UserAccountID"; "RESOURCE_ACCOUNT_ID_SHOULD_NOT_SURVIVE"),
        attr("ORGANIZATION_ID"; "RESOURCE_ORGANIZATION_ID_SHOULD_NOT_SURVIVE"),
        attr("repo.root"; "/Users/metric-fixture/RESOURCE_PATH_SHOULD_NOT_SURVIVE"),
        attr("code.file.path"; "/Users/metric-fixture/NESTED_PATH_SHOULD_NOT_SURVIVE"),
        attr("opaque.unc"; "\\\\metric-server\\share\\RESOURCE_UNC_PATH_SHOULD_NOT_SURVIVE")
      ] end
    )
    | (.resourceMetrics[].scopeMetrics[].metrics[] | select(.sum != null).sum.dataPoints[].attributes) += (
      if $agent == "claude_code" then [
        attr("session_id"; "claude-native-session-compat"),
        attr("auth.session.id"; "CLAUDE_DATAPOINT_NESTED_DOT_SESSION_SHOULD_NOT_SURVIVE"),
        attr("nested_session_id"; "CLAUDE_DATAPOINT_NESTED_UNDERSCORE_SESSION_SHOULD_NOT_SURVIVE"),
        attr("SESSION_ID"; "CLAUDE_DATAPOINT_UPPER_SESSION_SHOULD_NOT_SURVIVE"),
        attr("safe_label"; "safe-datapoint-label"),
        attr("safe.special"; "safe = quoted \"value\" \\ slash"),
        int_attr("safe.number"; "42"),
        attr("agent"; "DATAPOINT_RAW_AGENT_SHOULD_NOT_SURVIVE"),
        attr("client"; "DATAPOINT_RAW_CLIENT_SHOULD_NOT_SURVIVE"),
        attr("USER_ID"; "DATAPOINT_USER_ID_SHOULD_NOT_SURVIVE"),
        attr("enduser.id"; "DATAPOINT_ENDUSER_ID_SHOULD_NOT_SURVIVE"),
        attr("auth.user.email"; "DATAPOINT_NESTED_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("Account.ID"; "DATAPOINT_ACCOUNT_ID_SHOULD_NOT_SURVIVE"),
        attr("user.name"; "DATAPOINT_USER_NAME_SHOULD_NOT_SURVIVE"),
        attr("project-dir"; "/Users/metric-fixture/DATAPOINT_PATH_SHOULD_NOT_SURVIVE"),
        attr("opaque_value"; "/var/private/DATAPOINT_VALUE_PATH_SHOULD_NOT_SURVIVE")
      ] else [
        attr("safe_label"; "safe-datapoint-label"),
        attr("safe.special"; "safe = quoted \"value\" \\ slash"),
        int_attr("safe.number"; "42"),
        attr("agent"; "DATAPOINT_RAW_AGENT_SHOULD_NOT_SURVIVE"),
        attr("client"; "DATAPOINT_RAW_CLIENT_SHOULD_NOT_SURVIVE"),
        attr("session_id"; "CODEX_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE"),
        attr("model"; "CODEX_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE"),
        attr("workspace"; "CODEX_DATAPOINT_WORKSPACE_SHOULD_NOT_SURVIVE"),
        attr("originator"; "CODEX_DATAPOINT_ORIGINATOR_SHOULD_NOT_SURVIVE"),
        attr("session-source"; "CODEX_DATAPOINT_SESSION_SOURCE_SHOULD_NOT_SURVIVE"),
        attr("user.account.uuid"; "DATAPOINT_ACCOUNT_UUID_SHOULD_NOT_SURVIVE"),
        attr("enduser.id"; "DATAPOINT_ENDUSER_ID_SHOULD_NOT_SURVIVE"),
        attr("auth.user.email"; "DATAPOINT_NESTED_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("account_id"; "DATAPOINT_ACCOUNT_ID_SHOULD_NOT_SURVIVE"),
        attr("username"; "DATAPOINT_USER_NAME_SHOULD_NOT_SURVIVE"),
        attr("EMAIL"; "DATAPOINT_EMAIL_SHOULD_NOT_SURVIVE"),
        attr("project-dir"; "/Users/metric-fixture/DATAPOINT_PATH_SHOULD_NOT_SURVIVE"),
        attr("opaque_value"; "D:\\workspace\\DATAPOINT_WINDOWS_PATH_SHOULD_NOT_SURVIVE")
      ] end
    )
    | if $agent == "claude_code" then
        (.resourceMetrics[].scopeMetrics[].metrics[] | select(.sum != null).sum.dataPoints[].attributes) |=
          (map(select(.key != "model" and .key != "query_source" and .key != "skill_name" and .key != "agent_name" and .key != "decision")) + [
            attr("model"; "claude-opus-5[1m]"),
            attr("query_source"; "auxiliary"),
            attr("skill_name"; "risk-adaptive-engineering"),
            attr("agent_name"; "task-reviewer"),
            attr("decision"; "accept")
          ])
      else
        (.resourceMetrics[].scopeMetrics[].metrics[] | select(.sum != null).sum.dataPoints[].attributes) |=
          (map(select(.key != "model" and .key != "query_source" and .key != "skill_name" and .key != "agent_name" and .key != "decision")) + [
            attr("model"; "/Users/metric-fixture/MODEL_PATH_SHOULD_NOT_SURVIVE"),
            attr("query_source"; "token=QUERY_SOURCE_SECRET_SHOULD_NOT_SURVIVE"),
            attr("skill_name"; "raw prompt should not survive"),
            attr("agent_name"; "git status should not survive"),
            attr("decision"; "password")
          ])
      end
    | if $agent == "claude_code" then
        .resourceMetrics[0] as $source
        | $source.scopeMetrics[0].metrics[0].sum.dataPoints[0] as $source_point
        | .resourceMetrics += [
            free_string_keys[] as $key
            | signature_cases[] as $signature
            | ($source
                | .resource.attributes = [
                    attr("service.name"; "claude-code"),
                    attr($key; $signature.value)
                  ]
                | .scopeMetrics[0].metrics = [
                    (.scopeMetrics[0].metrics[0]
                      | .name = ("privacy.resource." + $key + "." + $signature.name)
                      | .sum.dataPoints = [
                          ($source_point | .attributes = [attr("type"; "input")])
                        ])
                  ]),
              ($source
                | .resource.attributes = [attr("service.name"; "claude-code")]
                | .scopeMetrics[0].metrics = [
                    (.scopeMetrics[0].metrics[0]
                      | .name = ("privacy.datapoint." + $key + "." + $signature.name)
                      | .sum.dataPoints = [
                          ($source_point | .attributes = [
                            attr("type"; "input"),
                            attr($key; $signature.value)
                          ])
                        ])
                  ])
          ]
      else . end
    | if $agent == "codex" then
        (.resourceMetrics[0]
          | .scopeMetrics[0].metrics = [.scopeMetrics[0].metrics[0]]
          | .scopeMetrics[0].metrics[0].sum.isMonotonic = false) as $source
        | $source.scopeMetrics[0].metrics[0].sum.dataPoints[0] as $source_point
        | .resourceMetrics += [
            ($source
              | .resource.attributes = [
                  attr("service.name"; "custom-metric-fixture"),
                  attr("safe.resource"; "safe-resource-label"),
                  attr("agent"; "UNKNOWN_RESOURCE_AGENT_SHOULD_NOT_SURVIVE"),
                  attr("client"; "UNKNOWN_RESOURCE_CLIENT_SHOULD_NOT_SURVIVE"),
                  attr("session_id"; "UNKNOWN_RESOURCE_SESSION_SHOULD_NOT_SURVIVE")
                ]
              | .scopeMetrics[].metrics[].name = "custom.metric"
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .attributes = [
                        attr("type"; "input"),
                        attr("safe_label"; "safe-datapoint-label"),
                        attr("agent"; "UNKNOWN_DATAPOINT_AGENT_SHOULD_NOT_SURVIVE"),
                        attr("client"; "UNKNOWN_DATAPOINT_CLIENT_SHOULD_NOT_SURVIVE"),
                        attr("session_id"; "UNKNOWN_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE")
                      ])
                ]),
            ($source
              | .resource.attributes = [
                  attr("service.name"; "custom-spoof-fixture"),
                  attr("agent"; "claude_code"),
                  attr("client"; "cli"),
                  attr("session.id"; "SPOOF_RESOURCE_SESSION_SHOULD_NOT_SURVIVE"),
                  attr("model"; "SPOOF_RESOURCE_MODEL_SHOULD_NOT_SURVIVE")
                ]
              | .scopeMetrics[0].metrics[0].name = "agent.telemetry.events"
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "7"
                    | .attributes = [
                        attr("agent"; "claude_code"),
                        attr("client"; "cli"),
                        attr("event_kind"; "approval"),
                        attr("session_id"; "SPOOF_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE"),
                        attr("model"; "SPOOF_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE"),
                        attr("spoof_marker"; "native-spoof")
                      ])
                ]),
            ($source
              | .resource.attributes = [
                  attr("service.name"; "normalized-spoof-fixture"),
                  attr("agent"; "codex"),
                  attr("client"; "desktop"),
                  attr("session_id"; "SPOOF_NORMALIZED_RESOURCE_SESSION_SHOULD_NOT_SURVIVE"),
                  attr("model"; "SPOOF_NORMALIZED_RESOURCE_MODEL_SHOULD_NOT_SURVIVE")
                ]
              | .scopeMetrics[0].metrics[0].name = "agent_telemetry_events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "11"
                    | .attributes = [
                        attr("agent"; "codex"),
                        attr("client"; "desktop"),
                        attr("event_kind"; "error"),
                        attr("session.id"; "SPOOF_NORMALIZED_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE"),
                        attr("model"; "SPOOF_NORMALIZED_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE"),
                        attr("spoof_marker"; "native-spoof-normalized")
                      ])
                ]),
            ($source
              | .resource.attributes = [
                  attr("service.name"; "redundant-separator-spoof-fixture"),
                  attr("agent"; "claude_code"),
                  attr("client"; "cli"),
                  attr("session.id"; "SPOOF_RESOURCE_SESSION_SHOULD_NOT_SURVIVE_REDUNDANT"),
                  attr("model"; "SPOOF_RESOURCE_MODEL_SHOULD_NOT_SURVIVE_REDUNDANT")
                ]
              | .scopeMetrics[0].metrics[0].name = "agent__telemetry__events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "13"
                    | .attributes = [
                        attr("agent"; "claude_code"),
                        attr("client"; "cli"),
                        attr("event_kind"; "approval"),
                        attr("session_id"; "SPOOF_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE_REDUNDANT"),
                        attr("model"; "SPOOF_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE_REDUNDANT"),
                        attr("spoof_marker"; "native-spoof-redundant-separators")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "unit-appended-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "agent.telemetry"
              | .scopeMetrics[0].metrics[0].unit = "events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "17"
                    | .attributes = [
                        attr("agent"; "codex"),
                        attr("client"; "desktop"),
                        attr("event_kind"; "error"),
                        attr("session_id"; "SPOOF_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE_UNIT_APPENDED"),
                        attr("model"; "SPOOF_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE_UNIT_APPENDED"),
                        attr("spoof_marker"; "native-spoof-unit-appended")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "total-token-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "agent.total.telemetry.events"
              | del(.scopeMetrics[0].metrics[0].unit)
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "19"
                    | .attributes = [
                        attr("agent"; "claude_code"),
                        attr("client"; "cli"),
                        attr("event_kind"; "approval"),
                        attr("session.id"; "SPOOF_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE_TOTAL_TOKEN"),
                        attr("model"; "SPOOF_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE_TOTAL_TOKEN"),
                        attr("spoof_marker"; "native-spoof-total-token")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "unit-namespace-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "agent"
              | .scopeMetrics[0].metrics[0].unit = "telemetry.events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "23"
                    | .attributes = [
                        attr("agent"; "codex"),
                        attr("client"; "ide"),
                        attr("event_kind"; "tool_activity"),
                        attr("session_id"; "SPOOF_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE_UNIT_NAMESPACE"),
                        attr("model"; "SPOOF_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE_UNIT_NAMESPACE"),
                        attr("spoof_marker"; "native-spoof-unit-namespace")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "case-total-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "AGENT--TOTAL.Telemetry_events"
              | .scopeMetrics[0].metrics[0].unit = "EVENTS"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "29"
                    | .attributes = [
                        attr("agent"; "claude_code"),
                        attr("client"; "cli"),
                        attr("event_kind"; "session_start"),
                        attr("session_id"; "SPOOF_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE_CASE_TOTAL"),
                        attr("model"; "SPOOF_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE_CASE_TOTAL"),
                        attr("spoof_marker"; "native-spoof-case-total")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "leading-total-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "total.agent.telemetry.events"
              | del(.scopeMetrics[0].metrics[0].unit)
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "37"
                    | .attributes = [
                        attr("agent"; "codex"),
                        attr("client"; "desktop"),
                        attr("event_kind"; "error"),
                        attr("spoof_marker"; "native-spoof-leading-total")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "leading-separator-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = ":agent.telemetry.events"
              | del(.scopeMetrics[0].metrics[0].unit)
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "41"
                    | .attributes = [
                        attr("agent"; "claude_code"),
                        attr("client"; "cli"),
                        attr("event_kind"; "approval"),
                        attr("spoof_marker"; "native-spoof-leading-separator")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "unit-only-namespace-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "total"
              | .scopeMetrics[0].metrics[0].unit = "agent.telemetry.events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "43"
                    | .attributes = [
                        attr("agent"; "codex"),
                        attr("client"; "ide"),
                        attr("event_kind"; "tool_activity"),
                        attr("spoof_marker"; "native-spoof-unit-only-namespace")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "split-agent-name-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "prefix--AgEnT"
              | .scopeMetrics[0].metrics[0].unit = "TeLeMeTrY..events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "47"
                    | .attributes = [
                        attr("spoof_marker"; "native-spoof-split-agent-name")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "split-telemetry-name-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "total::TeLeMeTrY"
              | .scopeMetrics[0].metrics[0].unit = "scope__AgEnT.events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "53"
                    | .attributes = [
                        attr("spoof_marker"; "native-spoof-split-telemetry-name")
                      ])
                ]),
            ($source
              | .resource.attributes = [attr("service.name"; "reversed-token-order-spoof-fixture")]
              | .scopeMetrics[0].metrics[0].name = "prefix.TeLeMeTrY--AgEnT.events"
              | del(.scopeMetrics[0].metrics[0].unit)
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "59"
                    | .attributes = [
                        attr("spoof_marker"; "native-spoof-reversed-token-order")
                      ])
                ]),
            ($source
              | .resource.attributes = [
                  attr("service.name"; "positive-agent-native-fixture"),
                  attr("safe.resource"; "safe-positive-resource")
                ]
              | .scopeMetrics[0].metrics[0].name = "agent.activity"
              | .scopeMetrics[0].metrics[0].unit = "events"
              | .scopeMetrics[0].metrics[0].sum.isMonotonic = true
              | .scopeMetrics[0].metrics[0].sum.dataPoints = [
                  ($source_point
                    | .asInt = "31"
                    | .attributes = [
                        attr("safe_label"; "safe-positive-native"),
                        attr("positive_marker"; "native-positive-agent-activity")
                      ])
                ])
          ]
      else . end
    | .resourceMetrics[].resource.attributes += sensitive_attrs("RESOURCE_METRIC")
    | (.resourceMetrics[].scopeMetrics[].metrics[] | select(.sum != null).sum.dataPoints[].attributes) += sensitive_attrs("DATAPOINT_METRIC")
  ' "$source_file" >"$rendered_file"
}

make_queue_recovery_fixture() {
  local source_file=$1
  local rendered_file=$2
  local session_id=$3

  jq --arg session_id "$session_id" '
    def attr($key; $value): {"key": $key, "value": {"stringValue": $value}};

    .resourceLogs[].scopeLogs[].logRecords[0].timeUnixNano as $time
    | .resourceLogs[].scopeLogs[].logRecords = [
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "QUEUE_RAW_BODY_SHOULD_NOT_REACH_DISK"},
          "attributes": [
            attr("event.name"; "codex.conversation_starts"),
            attr("event.id"; ($session_id + "-safe-event")),
            attr("session.id"; $session_id),
            attr("originator"; "codex_cli_rs"),
            attr("prompt"; "QUEUE_RAW_PROMPT_SHOULD_NOT_REACH_DISK"),
            attr("tool.command"; "QUEUE_RAW_COMMAND_SHOULD_NOT_REACH_DISK"),
            attr("tool.patch"; "QUEUE_RAW_PATCH_SHOULD_NOT_REACH_DISK"),
            attr("tool.arguments"; "QUEUE_RAW_ARGS_SHOULD_NOT_REACH_DISK"),
            attr("tool.output"; "QUEUE_RAW_OUTPUT_SHOULD_NOT_REACH_DISK"),
            attr("opaque.location"; "/Users/queue-fixture/QUEUE_RAW_ABSOLUTE_PATH_SHOULD_NOT_REACH_DISK")
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "QUEUE_RAW_PROMPT_EVENT_SHOULD_NOT_REACH_DISK"},
          "attributes": [
            attr("event.name"; "codex.user_prompt"),
            attr("event.id"; ($session_id + "-prompt-event")),
            attr("session.id"; $session_id),
            attr("prompt"; "QUEUE_RAW_PROMPT_EVENT_SHOULD_NOT_REACH_DISK")
          ]
        }
      ]
  ' "$source_file" >"$rendered_file"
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
          (if .key == 0 and (any(.value.attributes[]; .key == "success" or .key == "is_error") | not) then [
              {
                "key": "success",
                "value": {"stringValue": "RAW_LOG_SUCCESS_SHOULD_NOT_SURVIVE"}
              }
            ] else [] end) as $raw_success_canary
          | .value.attributes += ([
              {
                "key": "event.id",
                "value": {"stringValue": ("codex-fixture-event-" + (.key | tostring))}
              },
              {
                "key": "tool_category",
                "value": {"stringValue": "RAW_LOG_TOOL_CATEGORY_SHOULD_NOT_SURVIVE"}
              }
            ] + $raw_success_canary)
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

make_tool_boundary_fixture() {
  local source_file=$1
  local rendered_file=$2

  jq '
    def pattern_event($time; $tool; $session; $pattern):
      {
        "timeUnixNano": $time,
        "severityText": "INFO",
        "body": {"stringValue": "search pattern output"},
        "attributes": [
          {"key": "event.name", "value": {"stringValue": ("tool_result:" + $tool)}},
          {"key": "event.id", "value": {"stringValue": ($session + "-event")}},
          {"key": "session.id", "value": {"stringValue": $session}},
          {"key": "tool.name", "value": {"stringValue": $tool}},
          {"key": "tool.path", "value": {"stringValue": "src"}},
          {"key": "tool.pattern", "value": {"stringValue": $pattern}}
        ]
      };

    .resourceLogs[].resource.attributes += [{
      "key": "repo.root",
      "value": {"stringValue": "/Users/fixture-user/repo/sample"}
    }]
    | .resourceLogs[].scopeLogs[].logRecords[0].timeUnixNano as $time
    | .resourceLogs[].scopeLogs[].logRecords = [
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "long path output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Read"}},
            {"key": "event.id", "value": {"stringValue": "claude-read-long-path-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-read-long-path"}},
            {"key": "tool.name", "value": {"stringValue": "Read"}},
            {"key": "tool.path", "value": {"stringValue": ([range(0; 513) | "p"] | join(""))}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "long search pattern output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Grep"}},
            {"key": "event.id", "value": {"stringValue": "claude-grep-long-pattern-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-grep-long-pattern"}},
            {"key": "tool.name", "value": {"stringValue": "Grep"}},
            {"key": "tool.path", "value": {"stringValue": "src"}},
            {"key": "tool.pattern", "value": {"stringValue": ([range(0; 257) | "q"] | join(""))}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "entropy search output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Grep"}},
            {"key": "event.id", "value": {"stringValue": "claude-grep-entropy-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-grep-entropy"}},
            {"key": "tool.name", "value": {"stringValue": "Grep"}},
            {"key": "tool.path", "value": {"stringValue": "src"}},
            {"key": "tool.pattern", "value": {"stringValue": "A9b8C7d6E5f4G3h2I1j0K9l8M7n6O5p4"}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "complex shell output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Bash"}},
            {"key": "event.id", "value": {"stringValue": "claude-bash-complex-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-bash-complex"}},
            {"key": "tool.name", "value": {"stringValue": "Bash"}},
            {"key": "tool.command", "value": {"stringValue": "rg \"SECRET_SHELL_PATTERN_SHOULD_NOT_SURVIVE\" src | head"}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "resource root output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Read"}},
            {"key": "event.id", "value": {"stringValue": "claude-read-resource-root-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-read-resource-root"}},
            {"key": "tool.name", "value": {"stringValue": "Read"}},
            {"key": "tool.path", "value": {"stringValue": "/Users/fixture-user/repo/sample/src/resource.ts"}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "absolute traversal output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Read"}},
            {"key": "event.id", "value": {"stringValue": "claude-read-absolute-traversal-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-read-absolute-traversal"}},
            {"key": "tool.name", "value": {"stringValue": "Read"}},
            {"key": "tool.path", "value": {"stringValue": "/Users/fixture-user/repo/sample/../../private/ABSOLUTE_TRAVERSAL_SHOULD_NOT_SURVIVE.txt"}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "email pattern output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Grep"}},
            {"key": "event.id", "value": {"stringValue": "claude-grep-email-pattern-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-grep-email-pattern"}},
            {"key": "tool.name", "value": {"stringValue": "Grep"}},
            {"key": "tool.path", "value": {"stringValue": "src"}},
            {"key": "tool.pattern", "value": {"stringValue": "fixture-user@example.invalid"}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "absolute pattern output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Glob"}},
            {"key": "event.id", "value": {"stringValue": "claude-glob-absolute-pattern-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-glob-absolute-pattern"}},
            {"key": "tool.name", "value": {"stringValue": "Glob"}},
            {"key": "tool.path", "value": {"stringValue": "src"}},
            {"key": "tool.pattern", "value": {"stringValue": "/Users/a/x"}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "home pattern output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Grep"}},
            {"key": "event.id", "value": {"stringValue": "claude-grep-home-pattern-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-grep-home-pattern"}},
            {"key": "tool.name", "value": {"stringValue": "Grep"}},
            {"key": "tool.path", "value": {"stringValue": "src"}},
            {"key": "tool.pattern", "value": {"stringValue": "~/private"}}
          ]
        },
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "user identifier pattern output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "tool_result:Glob"}},
            {"key": "event.id", "value": {"stringValue": "claude-glob-user-pattern-event"}},
            {"key": "session.id", "value": {"stringValue": "claude-glob-user-pattern"}},
            {"key": "tool.name", "value": {"stringValue": "Glob"}},
            {"key": "tool.path", "value": {"stringValue": "src"}},
            {"key": "tool.pattern", "value": {"stringValue": "user_id=alice"}}
          ]
        },
        pattern_event($time; "Grep"; "claude-grep-anchored-absolute-pattern"; "^/Users/a/x"),
        pattern_event($time; "Glob"; "claude-glob-anchored-home-pattern"; "^~/private"),
        pattern_event($time; "Grep"; "claude-grep-account-id-pattern"; "account_id=alice"),
        pattern_event($time; "Glob"; "claude-glob-user-account-id-pattern"; "user_account_id=alice"),
        pattern_event($time; "Grep"; "claude-grep-user-account-uuid-pattern"; "user_account_uuid=alice"),
        pattern_event($time; "Glob"; "claude-glob-organization-id-pattern"; "organization_id=acme"),
        pattern_event($time; "Grep"; "claude-grep-json-account-id-pattern"; "\"account_id\":\"alice\""),
        pattern_event($time; "Glob"; "claude-glob-json-user-account-id-pattern"; "\"user_account_id\":\"alice\""),
        pattern_event($time; "Grep"; "claude-grep-json-user-account-uuid-pattern"; "\"user_account_uuid\":\"alice\""),
        pattern_event($time; "Glob"; "claude-glob-json-organization-id-pattern"; "\"organization_id\":\"acme\""),
        pattern_event($time; "Grep"; "claude-grep-embedded-account-id-pattern"; "xaccount_idz"),
        pattern_event($time; "Glob"; "claude-glob-embedded-user-account-id-pattern"; "xuser_account_idz"),
        pattern_event($time; "Grep"; "claude-grep-embedded-user-account-uuid-pattern"; "xuser_account_uuidz"),
        pattern_event($time; "Glob"; "claude-glob-embedded-organization-id-pattern"; "xorganization_idz"),
        pattern_event($time; "Grep"; "claude-grep-class-slash-pattern"; "^[/]Users/alice/private"),
        pattern_event($time; "Glob"; "claude-glob-escaped-slash-pattern"; "^\\/Users/alice/private"),
        pattern_event($time; "Grep"; "claude-grep-operator-path-pattern"; "^[.-0]Users[.-0]alice[.-0]private"),
        pattern_event($time; "Glob"; "claude-glob-operator-account-pattern"; "account[_]id.*alice"),
        pattern_event($time; "Grep"; "claude-grep-operator-email-pattern"; "alice[?-A]example[.]invalid"),
        pattern_event($time; "Glob"; "claude-glob-operator-secret-pattern"; "se[c]ret.*hunter2"),
        pattern_event($time; "Grep"; "claude-grep-operator-entropy-pattern"; "A9b8C7d6E5f4()G3h2I1j0K9l8()M7n6O5p4"),
        pattern_event($time; "Glob"; "claude-glob-operator-dot-pattern"; "render.dashboard"),
        pattern_event($time; "Grep"; "claude-grep-safe-pattern"; "^render_[a-z]+$"),
        pattern_event($time; "Glob"; "claude-glob-safe-code-pattern"; "render_dashboard")
      ]
  ' "$source_file" >"$rendered_file"
}

make_patch_allowlist_fixture() {
  local source_file=$1
  local rendered_file=$2

  jq '
    .resourceLogs[].scopeLogs[].logRecords[0].timeUnixNano as $time
    | .resourceLogs[].scopeLogs[].logRecords = [
        {
          "timeUnixNano": $time,
          "severityText": "INFO",
          "body": {"stringValue": "unsafe patch output"},
          "attributes": [
            {"key": "event.name", "value": {"stringValue": "codex.tool_result:apply_patch"}},
            {"key": "event.id", "value": {"stringValue": "codex-apply-patch-allowlist-event"}},
            {"key": "session.id", "value": {"stringValue": "codex-apply-patch-allowlist"}},
            {"key": "tool.name", "value": {"stringValue": "apply_patch"}},
            {"key": "repo.root", "value": {"stringValue": "/Users/fixture-user/repo/sample"}},
            {
              "key": "tool.patch",
              "value": {
                "stringValue": "*** Begin Patch\n*** Add File: C:\\Users\\alice\\secret.txt\n*** Add File: ..\\secret.txt\n*** Add File:  /Users/fixture-user/private/secret.txt\n*** Add File: \\\\server\\share\\secret.txt\n*** Add File: src\\backslash.ts\n*** Add File:  src/leading.ts\n*** Add File: src/trailing.ts \n*** Add File: src/\u0001control.ts\n*** Add File: safe\\..\\secret.ts\n*** Add File: safe/..\\secret.ts\n*** End Patch"
              }
            }
          ]
        }
      ]
  ' "$source_file" >"$rendered_file"
}

make_missing_tool_inputs_fixture() {
  local source_file=$1
  local rendered_file=$2

  jq '
    def attr($key; $value): {"key": $key, "value": $value};
    def tool_event($time; $tool; $session; $extra):
      {
        "timeUnixNano": $time,
        "severityText": "INFO",
        "body": {"stringValue": "missing tool input output"},
        "attributes": (
          [
            attr("event.name"; {"stringValue": ("tool_result:" + $tool)}),
            attr("event.id"; {"stringValue": ($session + "-event")}),
            attr("session.id"; {"stringValue": $session}),
            attr("tool.name"; {"stringValue": $tool})
          ] + $extra
        )
      };

    .resourceLogs[].resource.attributes += [{
      "key": "repo.root",
      "value": {"stringValue": "/Users/fixture-user/repo/sample"}
    }]
    | .resourceLogs[].scopeLogs[].logRecords[0].timeUnixNano as $time
    | .resourceLogs[].scopeLogs[].logRecords = [
        tool_event($time; "Read"; "claude-read-missing-path"; []),
        tool_event($time; "Read"; "claude-read-nonstring-path"; [attr("tool.path"; {"intValue": "7"})]),
        tool_event($time; "Grep"; "claude-grep-missing-path"; [attr("tool.pattern"; {"stringValue": "needle"})]),
        tool_event($time; "Grep"; "claude-grep-nonstring-path"; [attr("tool.path"; {"intValue": "7"}), attr("tool.pattern"; {"stringValue": "needle"})]),
        tool_event($time; "Glob"; "claude-glob-missing-path"; [attr("tool.pattern"; {"stringValue": "*.ts"})]),
        tool_event($time; "Glob"; "claude-glob-nonstring-path"; [attr("tool.path"; {"intValue": "7"}), attr("tool.pattern"; {"stringValue": "*.ts"})]),
        tool_event($time; "Edit"; "claude-edit-missing-path"; []),
        tool_event($time; "Edit"; "claude-edit-nonstring-path"; [attr("tool.path"; {"intValue": "7"})]),
        tool_event($time; "Write"; "claude-write-missing-path"; []),
        tool_event($time; "Write"; "claude-write-nonstring-path"; [attr("tool.path"; {"intValue": "7"})]),
        tool_event($time; "Grep"; "claude-grep-missing-pattern"; [attr("tool.path"; {"stringValue": "src"})]),
        tool_event($time; "Glob"; "claude-glob-nonstring-pattern"; [attr("tool.path"; {"stringValue": "src"}), attr("tool.pattern"; {"intValue": "7"})])
      ]
  ' "$source_file" >"$rendered_file"
}

make_final_review_path_fixture() {
  local claude_source=$1
  local codex_source=$2
  local rendered_file=$3

  jq --slurpfile codex "$codex_source" '
    def attr($key; $value): {"key": $key, "value": {"stringValue": $value}};
    def tool_event($time; $event; $id; $session; $tool; $extra): {
      "timeUnixNano": $time,
      "severityText": "INFO",
      "body": {"stringValue": "FINAL_REVIEW_PATH_RAW_BODY_SHOULD_NOT_SURVIVE"},
      "attributes": ([
        attr("event.name"; $event),
        attr("event.id"; $id),
        attr("session.id"; $session),
        attr("tool.name"; $tool)
      ] + $extra)
    };

    .resourceLogs[0] as $claude
    | $codex[0].resourceLogs[0] as $codex_resource
    | $claude.scopeLogs[0].logRecords[0].timeUnixNano as $time
    | {
        "resourceLogs": [
          ($claude
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/final-review-safe")]
            | .scopeLogs[0].logRecords = [
                tool_event($time; "tool_result:Read"; "final-path-unc"; "final-path-unc"; "Read"; [attr("tool.path"; "\\\\server\\share\\UNC_PATH_SHOULD_NOT_SURVIVE")]),
                tool_event($time; "tool_result:Read"; "final-path-rooted"; "final-path-rooted"; "Read"; [attr("tool.path"; "\\rooted\\ROOTED_PATH_SHOULD_NOT_SURVIVE")]),
                tool_event($time; "tool_result:Read"; "final-path-file-uri"; "final-path-file-uri"; "Read"; [attr("tool.path"; "file:///Users/fixture-user/FILE_URI_PATH_SHOULD_NOT_SURVIVE")]),
                tool_event($time; "tool_result:Read"; "final-path-file-remote"; "final-path-file-remote"; "Read"; [attr("tool.path"; "file://server/share/REMOTE_FILE_URI_SHOULD_NOT_SURVIVE")]),
                tool_event($time; "tool_result:Read"; "final-path-secret-relative"; "final-path-secret-relative"; "Read"; [attr("tool.path"; "src/secret/RELATIVE_SECRET_PATH_SHOULD_NOT_SURVIVE.ts")]),
                tool_event($time; "tool_result:Read"; "final-path-signature-relative-aws"; "final-path-signature-relative-aws"; "Read"; [attr("tool.path"; "src/AKIAABCDEFGHIJKLMNOP/aws.ts")]),
                tool_event($time; "tool_result:Read"; "final-path-signature-relative-github"; "final-path-signature-relative-github"; "Read"; [attr("tool.path"; "src/ghp_abcdefghijklmnopqrst/github.ts")]),
                tool_event($time; "tool_result:Read"; "final-path-signature-relative-email"; "final-path-signature-relative-email"; "Read"; [attr("tool.path"; "src/alice@example.com/email.ts")]),
                tool_event($time; "tool_result:Edit"; "final-path-signature-absolute-edit"; "final-path-signature-absolute-edit"; "Edit"; [attr("tool.path"; "/Users/fixture-user/repo/final-review-safe/src/AKIAABCDEFGHIJKLMNOP/edit.ts")]),
                tool_event($time; "tool_result:Read"; "final-path-safe-relative"; "final-path-safe-relative"; "Read"; [attr("tool.path"; "src/risk-adaptive-engineering/tasks-keeper.ts")])
              ]),
          ($claude
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/password-WORKSPACE_SECRET_SHOULD_NOT_SURVIVE")]
            | .scopeLogs[0].logRecords = [
                tool_event($time; "tool_result:Read"; "final-path-secret-workspace"; "final-path-secret-workspace"; "Read"; [attr("tool.path"; "src/main.ts")])
              ]),
          ($claude
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/AKIAABCDEFGHIJKLMNOP")]
            | .scopeLogs[0].logRecords = [
                tool_event($time; "tool_result:Read"; "final-path-signature-workspace-aws"; "final-path-signature-workspace-aws"; "Read"; [attr("tool.path"; "src/main.ts")])
              ]),
          ($claude
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/ghp_abcdefghijklmnopqrst")]
            | .scopeLogs[0].logRecords = [
                tool_event($time; "tool_result:Read"; "final-path-signature-workspace-github"; "final-path-signature-workspace-github"; "Read"; [attr("tool.path"; "src/main.ts")])
              ]),
          ($claude
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/alice@example.com")]
            | .scopeLogs[0].logRecords = [
                tool_event($time; "tool_result:Read"; "final-path-signature-workspace-email"; "final-path-signature-workspace-email"; "Read"; [attr("tool.path"; "src/main.ts")])
              ]),
          ($codex_resource
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/final-review-safe")]
            | .scopeLogs[0].logRecords = [
                tool_event($time; "codex.tool_result:apply_patch"; "final-path-secret-patch"; "final-path-secret-patch"; "apply_patch"; [
                  attr("tool.patch"; "*** Begin Patch\n*** Add File: src/token/PATCH_SECRET_PATH_SHOULD_NOT_SURVIVE.ts\n*** End Patch")
                ]),
                tool_event($time; "codex.tool_result:apply_patch"; "final-path-signature-patch"; "final-path-signature-patch"; "apply_patch"; [
                  attr("tool.patch"; "*** Begin Patch\n*** Add File: src/safe.ts\n*** Add File: src/ghp_abcdefghijklmnopqrst/unsafe.ts\n*** End Patch")
                ])
              ])
        ]
      }
  ' "$claude_source" >"$rendered_file"
}

make_final_review_token_fixture() {
  local codex_source=$1
  local rendered_file=$2

  jq '
    def sattr($key; $value): {"key": $key, "value": {"stringValue": $value}};
    def iattr($key; $value): {"key": $key, "value": {"intValue": ($value | tostring)}};
    def token_event($time; $session; $extra): {
      "timeUnixNano": $time,
      "severityText": "INFO",
      "body": {"stringValue": "FINAL_REVIEW_TOKEN_RAW_BODY_SHOULD_NOT_SURVIVE"},
      "attributes": ([
        sattr("event.name"; "codex.sse_event:response.completed"),
        sattr("event.id"; ($session + "-event")),
        sattr("session.id"; $session)
      ] + $extra)
    };

    .resourceLogs[0].scopeLogs[0].logRecords[0].timeUnixNano as $time
    | .resourceLogs[0].scopeLogs[0].logRecords = [
        token_event($time; "final-token-invalid-reasoning"; [
          iattr("input_token_count"; 20), iattr("cached_token_count"; 5),
          iattr("cache_write_token_count"; 2), iattr("output_token_count"; 4),
          sattr("reasoning_token_count"; "not-an-integer"), iattr("total_token_count"; 24)
        ]),
        token_event($time; "final-token-invalid-total"; [
          iattr("input_token_count"; 30), iattr("cached_token_count"; 10),
          iattr("output_token_count"; 6), iattr("reasoning_token_count"; 2),
          iattr("total_token_count"; -1)
        ]),
        token_event($time; "final-token-missing-input"; [
          iattr("cached_token_count"; 3), iattr("output_token_count"; 5),
          iattr("reasoning_token_count"; 1), iattr("total_token_count"; 5)
        ]),
        token_event($time; "final-token-invalid-output"; [
          iattr("input_token_count"; 12), iattr("cached_token_count"; 4),
          sattr("output_token_count"; "not-an-integer"), iattr("reasoning_token_count"; 2),
          iattr("total_token_count"; 12)
        ])
      ]
  ' "$codex_source" >"$rendered_file"
}

make_final_review_claude_token_fixture() {
  local claude_source=$1
  local rendered_file=$2

  jq '
    def sattr($key; $value): {"key": $key, "value": {"stringValue": $value}};
    def iattr($key; $value): {"key": $key, "value": {"intValue": ($value | tostring)}};
    def token_event($time; $session; $extra): {
      "timeUnixNano": $time,
      "severityText": "INFO",
      "body": {"stringValue": "FINAL_REVIEW_CLAUDE_TOKEN_RAW_BODY_SHOULD_NOT_SURVIVE"},
      "attributes": ([
        sattr("event.name"; "api_request"),
        sattr("event.id"; ($session + "-event")),
        sattr("session.id"; $session)
      ] + $extra)
    };

    .resourceLogs[0].scopeLogs[0].logRecords[0].timeUnixNano as $time
    | .resourceLogs[0].scopeLogs[0].logRecords = [
        token_event($time; "final-token-claude-invalid-cached"; [
          iattr("input_tokens"; 10), sattr("cache_read_tokens"; "not-an-integer"),
          iattr("cache_creation_tokens"; 2), iattr("output_tokens"; 3),
          iattr("total_tokens"; 15)
        ]),
        token_event($time; "final-token-claude-missing-cache-write"; [
          iattr("input_tokens"; 10), iattr("cache_read_tokens"; 4),
          iattr("output_tokens"; 3), iattr("total_tokens"; 13)
        ]),
        token_event($time; "final-token-claude-invalid-cache-write"; [
          iattr("input_tokens"; 10), iattr("cache_read_tokens"; 4),
          sattr("cache_creation_tokens"; "not-an-integer"),
          iattr("output_tokens"; 3), iattr("total_tokens"; 13)
        ])
      ]
  ' "$claude_source" >"$rendered_file"
}

make_final_review_event_id_fixture() {
  local claude_source=$1
  local codex_source=$2
  local rendered_file=$3
  local base_seconds

  base_seconds="$(date +%s)"
  jq --slurpfile codex "$codex_source" \
    --arg time1 "${base_seconds}000000000" \
    --arg time2 "$((base_seconds + 1))000000000" '
    def attr($key; $value): {"key": $key, "value": {"stringValue": $value}};
    def provider_event($time; $event; $session): {
      "timeUnixNano": $time,
      "severityText": "INFO",
      "body": {"stringValue": "FINAL_REVIEW_EVENT_ID_RAW_BODY_SHOULD_NOT_SURVIVE"},
      "attributes": [
        attr("event.name"; $event),
        attr("event.id"; "final-review-reused-provider-id"),
        attr("session.id"; $session)
      ]
    };
    def trace_event($time; $session): {
      "timeUnixNano": $time,
      "traceId": "0123456789abcdef0123456789abcdef",
      "spanId": "0123456789abcdef",
      "severityText": "INFO",
      "body": {"stringValue": "FINAL_REVIEW_TRACE_RAW_BODY_SHOULD_NOT_SURVIVE"},
      "attributes": [
        attr("event.name"; "trace.fixture"),
        attr("session.id"; $session)
      ]
    };

    .resourceLogs[0] as $claude
    | $codex[0].resourceLogs[0] as $codex_resource
    | {
        "resourceLogs": [
          ($claude
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/final-review-event-id")]
            | .scopeLogs[0].logRecords = [
                provider_event($time1; "shared.fixture"; "final-event-id-base"),
                provider_event($time2; "shared.fixture"; "final-event-id-base"),
                provider_event($time1; "shared.fixture"; "final-event-id-other-session"),
                provider_event($time1; "other.fixture"; "final-event-id-base"),
                trace_event($time1; "final-event-id-trace-base"),
                trace_event($time2; "final-event-id-trace-base"),
                trace_event($time1; "final-event-id-trace-other-session")
              ]),
          ($codex_resource
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/final-review-event-id")]
            | .scopeLogs[0].logRecords = [
                provider_event($time1; "shared.fixture"; "final-event-id-base")
              ])
        ]
      }
  ' "$claude_source" >"$rendered_file"
}

make_final_review_unknown_event_fixture() {
  local claude_source=$1
  local codex_source=$2
  local rendered_file=$3

  jq --slurpfile codex "$codex_source" '
    def attr($key; $value): {"key": $key, "value": {"stringValue": $value}};
    def event($time; $name; $session): {
      "timeUnixNano": $time,
      "severityText": "INFO",
      "body": {"stringValue": "FINAL_REVIEW_UNKNOWN_RAW_BODY_SHOULD_NOT_SURVIVE"},
      "attributes": ([
        attr("event.id"; ($session + "-event")),
        attr("session.id"; $session)
      ] + (if $name == null then [] else [attr("event.name"; $name)] end))
    };

    .resourceLogs[0] as $claude
    | $codex[0].resourceLogs[0] as $codex_resource
    | $claude.scopeLogs[0].logRecords[0].timeUnixNano as $time
    | {
        "resourceLogs": [
          ($claude
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/final-review-unknown")]
            | .scopeLogs[0].logRecords = [
                event($time; "claude_code.some_new_event"; "final-unknown-claude-prefixed"),
                event($time; "some_new_event"; "final-unknown-claude-unprefixed"),
                event($time; null; "final-unknown-claude-missing"),
                event($time; "api_retries_exhausted"; "final-known-claude-retry")
              ]),
          ($codex_resource
            | .resource.attributes += [attr("repo.root"; "/Users/fixture-user/repo/final-review-unknown")]
            | .scopeLogs[0].logRecords = [
                event($time; "codex.some_new_event"; "final-unknown-codex-prefixed"),
                event($time; "codex.api_request"; "final-known-codex-api")
              ])
        ]
      }
  ' "$claude_source" >"$rendered_file"
}

fetch_final_review_logs() {
  local result_file=$1

  curl -fsS -G \
    --data-urlencode 'query={schema_version="1"}' \
    --data-urlencode "start=$query_start" \
    --data-urlencode 'direction=forward' \
    --data-urlencode 'limit=5000' \
    http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file"
}

assert_final_review_path_contract() {
  local result_file="$tmp_dir/final-review-path-result.json"

  fetch_final_review_logs "$result_file"
  if ! jq -e '
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select((.session_id? // "") | startswith("final-path-"))
    ] as $events
    | ($events | length == 16)
      and all($events[] | select(.session_id != "final-path-safe-relative"); .normalization_status == "partial")
      and any($events[];
        .session_id == "final-path-safe-relative"
        and .normalization_status == "complete"
        and .file_path == "src/risk-adaptive-engineering/tasks-keeper.ts"
      )
      and all($events[] | select(
        .session_id != "final-path-secret-workspace"
        and (.session_id | startswith("final-path-signature-workspace-") | not)
        and .session_id != "final-path-safe-relative"
      );
        (has("file_path") | not) and (has("target_paths") | not)
      )
      and all($events[] | select(
        .session_id == "final-path-secret-workspace"
        or (.session_id | startswith("final-path-signature-workspace-"))
      );
        (has("workspace") | not) and .file_path == "src/main.ts"
      )
      and all($events[] | select(.session_id == "final-path-secret-patch" or .session_id == "final-path-signature-patch");
        (has("target_paths") | not)
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: UNC/rooted backslash/file URI/secret-bearing pathのprivacy境界が一致しません' >&2
    jq -c '[.data.result[].values[]?[1] | fromjson | select((.session_id? // "") | startswith("final-path-"))]' "$result_file" >&2
    return 1
  fi

  if grep -Eq 'UNC_PATH_SHOULD_NOT_SURVIVE|ROOTED_PATH_SHOULD_NOT_SURVIVE|FILE_URI_PATH_SHOULD_NOT_SURVIVE|REMOTE_FILE_URI_SHOULD_NOT_SURVIVE|RELATIVE_SECRET_PATH_SHOULD_NOT_SURVIVE|WORKSPACE_SECRET_SHOULD_NOT_SURVIVE|PATCH_SECRET_PATH_SHOULD_NOT_SURVIVE|AKIAABCDEFGHIJKLMNOP|ghp_abcdefghijklmnopqrst|alice@example.com' "$result_file"; then
    echo 'NG: 危険pathまたはsecret-bearing pathの値がLokiへ残りました' >&2
    return 1
  fi
}

assert_final_review_token_contract() {
  local result_file="$tmp_dir/final-review-token-result.json"

  fetch_final_review_logs "$result_file"
  if ! jq -e '
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select((.session_id? // "") | startswith("final-token-"))
    ] as $events
    | ($events | length == 7)
      and any($events[];
        .session_id == "final-token-invalid-reasoning"
        and .normalization_status == "partial"
        and .input_tokens == 20 and .cached_input_tokens == 5
        and .cache_write_input_tokens == 2 and .output_tokens == 4
        and .reported_total_tokens == 24 and .logical_input_tokens == 20
        and .uncached_input_tokens == 15 and .derived_total_tokens == 24
        and (has("reasoning_output_tokens") | not)
      )
      and any($events[];
        .session_id == "final-token-invalid-total"
        and .normalization_status == "partial"
        and .input_tokens == 30 and .cached_input_tokens == 10
        and .output_tokens == 6 and .reasoning_output_tokens == 2
        and .logical_input_tokens == 30 and .uncached_input_tokens == 20
        and .derived_total_tokens == 36
        and (has("reported_total_tokens") | not)
      )
      and any($events[];
        .session_id == "final-token-missing-input"
        and .normalization_status == "partial"
        and .cached_input_tokens == 3 and .output_tokens == 5
        and .reasoning_output_tokens == 1 and .reported_total_tokens == 5
        and (has("input_tokens") | not) and (has("logical_input_tokens") | not)
        and (has("uncached_input_tokens") | not) and (has("derived_total_tokens") | not)
      )
      and any($events[];
        .session_id == "final-token-invalid-output"
        and .normalization_status == "partial"
        and .input_tokens == 12 and .cached_input_tokens == 4
        and .reasoning_output_tokens == 2 and .reported_total_tokens == 12
        and .logical_input_tokens == 12 and .uncached_input_tokens == 8
        and (has("output_tokens") | not) and (has("derived_total_tokens") | not)
      )
      and any($events[];
        .session_id == "final-token-claude-invalid-cached"
        and .normalization_status == "partial"
        and .input_tokens == 10 and .cache_write_input_tokens == 2
        and .output_tokens == 3 and .reported_total_tokens == 15
        and .uncached_input_tokens == 12
        and (has("cached_input_tokens") | not)
        and (has("logical_input_tokens") | not) and (has("derived_total_tokens") | not)
      )
      and any($events[];
        .session_id == "final-token-claude-missing-cache-write"
        and .normalization_status == "complete"
        and .input_tokens == 10 and .cached_input_tokens == 4
        and .output_tokens == 3 and .reported_total_tokens == 13
        and (has("cache_write_input_tokens") | not)
        and (has("logical_input_tokens") | not) and (has("uncached_input_tokens") | not)
        and (has("derived_total_tokens") | not)
      )
      and any($events[];
        .session_id == "final-token-claude-invalid-cache-write"
        and .normalization_status == "partial"
        and .input_tokens == 10 and .cached_input_tokens == 4
        and .output_tokens == 3 and .reported_total_tokens == 13
        and (has("cache_write_input_tokens") | not)
        and (has("logical_input_tokens") | not) and (has("uncached_input_tokens") | not)
        and (has("derived_total_tokens") | not)
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: token fieldの独立validationまたはderived依存条件が一致しません' >&2
    jq -c '[.data.result[].values[]?[1] | fromjson | select((.session_id? // "") | startswith("final-token-"))]' "$result_file" >&2
    return 1
  fi
}

assert_final_review_event_id_contract() {
  local result_file="$tmp_dir/final-review-event-id-result.json"

  fetch_final_review_logs "$result_file"
  if ! jq -e '
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select((.session_id? // "") | startswith("final-event-id-"))
    ] as $events
    | ($events | length == 8)
      and ([$events[].event_id] | unique | length == 6)
      and ([ $events[] | select(.session_id == "final-event-id-base" and .source_event == "shared.fixture" and .event_id != null) ] as $base
        | ($base | length == 3))
      and ([ $events[] | select(.session_id == "final-event-id-trace-base") | .event_id ] | unique | length == 1)
      and ([ $events[] | select(.session_id == "final-event-id-other-session") | .event_id ][0]
        != [ $events[] | select(.session_id == "final-event-id-base" and .source_event == "shared.fixture") | .event_id ][0])
      and ([ $events[] | select(.session_id == "final-event-id-base" and .source_event == "other.fixture") | .event_id ][0]
        != [ $events[] | select(.session_id == "final-event-id-base" and .source_event == "shared.fixture") | .event_id ][0])
      and ([ $events[] | select(.session_id == "final-event-id-trace-other-session") | .event_id ][0]
        != [ $events[] | select(.session_id == "final-event-id-trace-base") | .event_id ][0])
  ' "$result_file" >/dev/null; then
    echo 'NG: event IDがagent/session/source_event/source identifierでnamespaceされていません' >&2
    jq -c '[.data.result[] as $result | $result.values[]?[1] | fromjson | select((.session_id? // "") | startswith("final-event-id-")) | {agent:$result.stream.agent,session_id,source_event,event_id,event_timestamp}]' "$result_file" >&2
    return 1
  fi

  local dedupe_query dedupe_file="$tmp_dir/final-review-event-id-dedupe.json"
  dedupe_query='count by (agent) (sum by (agent, event_id) (count_over_time({schema_version="1"} | json | workspace="final-review-event-id" | event_id != "" [5m])))'
  curl -fsS -G --data-urlencode "query=$dedupe_query" \
    http://127.0.0.1:13100/loki/api/v1/query >"$dedupe_file"
  if ! jq -e '
    .status == "success"
    and any(.data.result[]; .metric.agent == "claude_code" and (.value[1] | tonumber) == 5)
    and any(.data.result[]; .metric.agent == "codex" and (.value[1] | tonumber) == 1)
  ' "$dedupe_file" >/dev/null; then
    echo 'NG: dashboard-style event_id dedupeでClaude=5/Codex=1になりません' >&2
    cat "$dedupe_file" >&2
    return 1
  fi
}

assert_final_review_unknown_event_contract() {
  local result_file="$tmp_dir/final-review-unknown-result.json"

  fetch_final_review_logs "$result_file"
  if ! jq -e '
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select(((.session_id? // "") | startswith("final-unknown-")) or ((.session_id? // "") | startswith("final-known-")))
    ] as $events
    | ($events | length == 6)
      and ([ $events[] | select((.session_id? // "") | startswith("final-unknown-")) ] | length == 4)
      and all($events[] | select((.session_id? // "") | startswith("final-unknown-"));
        .unknown_event == true and .normalization_status == "partial"
      )
      and all($events[] | select((.session_id? // "") | startswith("final-known-"));
        (.unknown_event != true) and .normalization_status == "complete"
      )
      and any($events[]; .session_id == "final-known-claude-retry" and .source_event == "claude_code.api_retries_exhausted")
      and any($events[]; .session_id == "final-known-codex-api" and .source_event == "codex.api_request")
  ' "$result_file" >/dev/null; then
    echo 'NG: known event catalogまたはbody unknown_event markerが一致しません' >&2
    jq -c '[.data.result[] as $result | $result.values[]?[1] | fromjson | select(((.session_id? // "") | startswith("final-unknown-")) or ((.session_id? // "") | startswith("final-known-"))) | {stream:$result.stream,line:.}]' "$result_file" >&2
    return 1
  fi

  if jq -e 'any(.data.result[]; .stream | has("unknown_event"))' "$result_file" >/dev/null; then
    echo 'NG: unknown_event markerがindexed stream labelへ追加されました' >&2
    return 1
  fi

  local marker_file="$tmp_dir/final-review-unknown-marker.json"
  run_session_health_loki_query \
    "$telemetry_health_dashboard_path" "Unknown event / client" A "$marker_file" \
    '.*' '' '.*' '' 'final-review-unknown'
  if ! jq -e '
    .status == "success"
    and any(.data.result[]; .metric.agent == "claude_code" and (.value[1] | tonumber) == 3)
    and any(.data.result[]; .metric.agent == "codex" and (.value[1] | tonumber) == 1)
  ' "$marker_file" >/dev/null; then
    echo 'NG: Telemetry Health unknown_event targetがClaude=3/Codex=1になりません' >&2
    cat "$marker_file" >&2
    return 1
  fi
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
    if curl -fsS -G \
      --data-urlencode 'query={schema_version="1"}' \
      --data-urlencode "start=$query_start" \
      http://127.0.0.1:13100/loki/api/v1/query_range \
      | jq -e '.status == "success" and (.data.result | length > 0)' >/dev/null \
      && curl -fsS http://127.0.0.1:18889/metrics \
      | grep 'agent_telemetry_events_total' >/dev/null; then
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
    "event_id", "source_event", "normalization_status", "session_id", "turn_id", "success",
    "event_timestamp", "model", "workspace", "workspace_basis", "originator",
    "session_source", "duration_ms", "app_version", "approval_policy", "sandbox_policy",
    "approval_decision", "attempt", "retry_count",
    "usage_scope", "input_tokens", "cached_input_tokens", "cache_write_input_tokens",
    "output_tokens", "reasoning_output_tokens", "reported_total_tokens",
    "logical_input_tokens", "uncached_input_tokens", "derived_total_tokens",
    "operation", "tool_native", "file_path", "target_paths", "path_scope",
    "reference_confidence", "search_pattern", "command_category", "detection_source",
    "targets_truncated", "unknown_event", "event_id_basis", "tool_args_shape"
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

  if ! jq -e '
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | {stream: $result.stream, line: .}
    ] as $events
    | any($events[];
        .line.source_event == "claude_code.session_start"
        and .line.session_id == "claude-behavior-session"
        and .stream.event_kind == "session_start"
      )
      and any($events[];
        .line.source_event == "codex.conversation_starts"
        and .line.session_id == "codex-behavior-session"
        and .line.app_version == "0.99.0"
        and .line.approval_policy == "on-request"
        and .line.sandbox_policy == "workspace-write"
        and .stream.event_kind == "session_start"
      )
      and any($events[];
        .line.source_event == "claude_code.tool_decision"
        and .line.session_id == "claude-behavior-session"
        and .line.approval_decision == "accept"
        and .line.approval_policy == "on-request"
        and .line.sandbox_policy == "workspace-write"
        and .line.app_version == "1.2.3"
        and .stream.event_kind == "approval"
      )
      and any($events[];
        .line.source_event == "codex.tool_decision"
        and .line.session_id == "codex-behavior-session"
        and .line.approval_decision == "approved_with_amendment"
        and .stream.event_kind == "approval"
      )
      and any($events[];
        .line.source_event == "claude_code.api_error"
        and .line.session_id == "claude-behavior-session"
        and .line.attempt == 3
        and .line.success == false
        and .stream.event_kind == "error"
        and .stream.success == "false"
      )
      and any($events[];
        .line.source_event == "claude_code.api_request"
        and .line.session_id == "claude-behavior-session"
        and (.line | has("success") | not)
        and (.stream | has("success") | not)
      )
      and any($events[];
        .line.source_event == "codex.api_request"
        and .line.session_id == "codex-behavior-session"
        and .line.attempt == 2
        and .line.success == false
        and .stream.event_kind == "error"
      )
      and any($events[];
        .line.source_event == "codex.api_request"
        and .line.success == true
        and .stream.success == "true"
      )
      and any($events[];
        .line.source_event == "claude_code.tool_result"
        and .line.session_id == "claude-behavior-session"
        and .line.tool_native == "Write"
        and .line.success == true
        and .stream.success == "true"
        and (.line | has("approval_decision") | not)
        and (.line | has("attempt") | not)
      )
      and any($events[];
        .line.source_event == "codex.tool_result:apply_patch"
        and .line.session_id == "codex-behavior-session"
        and (.line | has("approval_decision") | not)
        and (.line | has("attempt") | not)
      )
      and any($events[];
        .line.source_event == "claude_code.tool_result"
        and .line.tool_native == "Read"
        and .stream.event_kind == "tool_activity"
        and .stream.tool_category == "file"
        and .line.success == true
        and .stream.success == "true"
      )
      and any($events[];
        .line.source_event == "claude_code.compaction"
        and .line.success == true
        and .stream.success == "true"
      )
      and any($events[];
        .line.source_event == "claude_code.skill_activated"
        and .stream.event_kind == "tool_activity"
        and .stream.tool_category == "skill"
        and .line.operation == "execute"
      )
      and any($events[];
        .line.source_event == "claude_code.tool_decision"
        and .line.approval_decision == "reject"
        and (.line | has("approval_policy") | not)
        and (.line | has("sandbox_policy") | not)
        and .stream.event_kind == "approval"
      )
      and any($events[];
        .line.source_event == "claude_code.tool_result"
        and .line.search_pattern == "[REDACTED]"
        and .stream.event_kind == "tool_activity"
        and .stream.tool_category == "search"
      )
      and any($events[];
        .line.source_event == "claude_code.subagent_completed"
        and .stream.event_kind == "tool_activity"
        and .stream.tool_category == "subagent"
        and .line.operation == "execute"
      )
      and all(["claude-behavior-invalid", "codex-behavior-invalid"][];
        . as $session
        | any($events[];
            .line.session_id == $session
            and .line.normalization_status == "partial"
            and (.line | has("approval_decision") | not)
            and (.line | has("attempt") | not)
            and (.line | has("success") | not)
            and (.line | has("approval_policy") | not)
            and (.line | has("sandbox_policy") | not)
            and (.line | has("app_version") | not)
          )
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: behavior safe fieldのclosed set、event分類、またはfail-closed境界が一致しません' >&2
    jq -c '[
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^(claude|codex)-behavior"))
      | {stream: $result.stream, line: .}
    ]' "$result_file" >&2
    return 1
  fi

  if ! jq -e '
    [.data.result[].values[]?[1] | fromjson] as $lines
    | [
        $lines[]
        | select((.session_id // "") | test("^claude-(read|grep|glob|edit|write)-(missing|nonstring)-path$"))
      ] as $missing_targets
    | [
        $lines[]
        | select(.session_id == "claude-grep-missing-pattern" or .session_id == "claude-glob-nonstring-pattern")
      ] as $missing_patterns
    | ($missing_targets | length == 10)
      and all($missing_targets[];
        .normalization_status == "partial"
        and (has("file_path") | not)
        and (has("target_paths") | not)
      )
      and ($missing_patterns | length == 2)
      and all($missing_patterns[];
        .normalization_status == "partial"
        and .file_path == "src"
        and (has("search_pattern") | not)
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: dedicated toolの必須targetまたはsearch pattern欠落・非文字列がpartialになりません' >&2
    jq -c '[
      .data.result[].values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^claude-(read|grep|glob|edit|write)-(missing|nonstring)-"))
    ]' "$result_file" >&2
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
        or .stream.tool_category == "code_mode"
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
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | {stream: $result.stream, line: .}
    ] as $events
    | all($events[];
        if (.line | has("success")) then
          (.line.success | type) == "boolean"
          and .stream.success == (.line.success | tostring)
        else
          (.stream | has("success") | not)
        end
      )
      and any($events[];
        .line.session_id == "claude-dashboard-session"
        and .line.source_event == "claude_code.session_start"
        and .line.success == true
        and .line.duration_ms == 8
        and .line.model == "claude-3-7-sonnet"
        and .line.workspace == "comparison-bench"
        and .line.workspace_basis == "repo"
        and .line.originator == "cli"
        and .line.session_source == "cli"
      )
      and any($events[];
        .line.session_id == "claude-dashboard-session"
        and .line.source_event == "claude_code.api_request"
        and .line.success == false
        and .line.duration_ms == 120.5
        and .line.model == "claude-3-7-sonnet"
        and .line.workspace == "comparison-bench"
        and .line.originator == "cli"
        and .line.session_source == "cli"
      )
      and any($events[];
        .line.session_id == "claude-dashboard-session"
        and .line.source_event == "tool_result:Read"
        and .line.success == true
        and .line.duration_ms == 25
      )
      and any($events[];
        .line.session_id == "codex-dashboard-session"
        and .line.source_event == "codex.conversation_starts"
        and .line.success == true
        and .line.duration_ms == 7
        and .line.model == "gpt-5.6-sol"
        and .line.workspace == "comparison-bench"
        and .line.workspace_basis == "repo"
        and .line.originator == "codex_cli_rs"
        and .line.session_source == "cli"
      )
      and any($events[];
        .line.session_id == "codex-dashboard-session"
        and .line.source_event == "codex.sse_event:response.completed"
        and .line.success == true
        and .line.duration_ms == 150
        and .line.model == "gpt-5.6-sol"
        and .line.workspace == "comparison-bench"
        and .line.originator == "codex_cli_rs"
        and .line.session_source == "cli"
      )
      and any($events[];
        .line.session_id == "codex-dashboard-session"
        and .line.source_event == "codex.tool_result:apply_patch"
        and .line.success == true
        and .line.duration_ms == 30
      )
      and any($events[];
        .line.session_id == "codex-dashboard-desktop-failure"
        and .stream.client == "desktop"
        and .line.success == false
        and .line.duration_ms == 90.25
      )
      and all(["claude-schema-invalid", "codex-schema-invalid"][];
        . as $session
        | any($events[];
          .line.session_id == $session
          and .line.normalization_status == "partial"
          and (.line | has("success") | not)
          and (.line | has("duration_ms") | not)
          and (.line | has("model") | not)
          and (.line | has("originator") | not)
          and (.line | has("session_source") | not)
        )
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: success/duration/common fieldのsafe schemaまたはbody/label型境界が一致しません' >&2
    jq -c '[
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^(claude|codex)-(dashboard|schema)"))
      | {stream: $result.stream, line: .}
    ]' "$result_file" >&2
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

  if ! jq -e '
    [.data.result[].values[]?[1] | fromjson] as $lines
    | [
        {session: "claude-grep-anchored-absolute-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-anchored-home-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-account-id-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-user-account-id-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-user-account-uuid-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-organization-id-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-json-account-id-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-json-user-account-id-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-json-user-account-uuid-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-json-organization-id-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-embedded-account-id-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-embedded-user-account-id-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-embedded-user-account-uuid-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-embedded-organization-id-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-class-slash-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-escaped-slash-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-operator-path-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-operator-account-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-operator-email-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-operator-secret-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-operator-entropy-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-operator-dot-pattern", expected: "[REDACTED]"},
        {session: "claude-grep-safe-pattern", expected: "[REDACTED]"},
        {session: "claude-glob-safe-code-pattern", expected: "render_dashboard"}
      ] as $expected
    | all($expected[];
        . as $want
        | any($lines[];
            .session_id == $want.session
            and .search_pattern == $want.expected
          )
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: 専用search patternのfail-closed privacyまたは安全値保持が一致しません' >&2
    jq -c '[
      .data.result[].values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^claude-(grep|glob)-(anchored|account|user-account|organization|json|embedded|class-slash|escaped-slash|operator|safe)"))
      | {session_id, search_pattern}
    ]' "$result_file" >&2
    return 1
  fi

  local forbidden
  for forbidden in \
    PROMPT_SHOULD_NOT_SURVIVE OUTPUT_SHOULD_NOT_SURVIVE \
    PATCH_SHOULD_NOT_SURVIVE MALFORMED_PATCH_SHOULD_NOT_SURVIVE \
    PATCH_UNSAFE_OUTPUT_SHOULD_NOT_SURVIVE PATCH_PARENT_TARGET_SHOULD_NOT_SURVIVE \
    READ_OUTPUT_SHOULD_NOT_SURVIVE \
    SHELL_OUTPUT_SHOULD_NOT_SURVIVE CODEX_SHELL_OUTPUT_SHOULD_NOT_SURVIVE \
    SEARCH_OUTPUT_SHOULD_NOT_SURVIVE SECRET_SEARCH_VALUE_SHOULD_NOT_SURVIVE \
    SECRET_SHELL_PATTERN_SHOULD_NOT_SURVIVE \
    MCP_ARGS_SHOULD_NOT_SURVIVE WEB_ARGS_SHOULD_NOT_SURVIVE \
    SKILL_ARGS_SHOULD_NOT_SURVIVE SUBAGENT_ARGS_SHOULD_NOT_SURVIVE \
    TOOL_SPOOF_OUTPUT_SHOULD_NOT_SURVIVE \
    TOOL_SPOOF_PATH_SHOULD_NOT_SURVIVE \
    sk-fixture-secret-should-not-survive \
    SESSION_TAIL_SHOULD_NOT_SURVIVE UNSUPPORTED_EVENT_SHOULD_NOT_SURVIVE \
    RAW_SERVICE_SHOULD_NOT_SURVIVE RESOURCE_ATTRIBUTE_SHOULD_NOT_SURVIVE \
    RAW_LOG_TOOL_CATEGORY_SHOULD_NOT_SURVIVE RAW_LOG_SUCCESS_SHOULD_NOT_SURVIVE \
    RAW_RESOURCE_TOOL_CATEGORY_SHOULD_NOT_SURVIVE RAW_RESOURCE_SUCCESS_SHOULD_NOT_SURVIVE \
    SCOPE_NAME_SHOULD_NOT_SURVIVE SCOPE_VERSION_SHOULD_NOT_SURVIVE \
    SCOPE_ATTRIBUTE_SHOULD_NOT_SURVIVE SEVERITY_TEXT_SHOULD_NOT_SURVIVE \
    codex.user_prompt unsafe.fixture not-a-number \
    '*** Begin Patch' '*** Add File:' 'rg password' 'pytest tests/test_app.py' \
    'git status' 'npm run build' 'printf safe' \
    EXTERNAL_PATH_SHOULD_NOT_SURVIVE ROOT_UNKNOWN_PREFIX_SHOULD_NOT_SURVIVE \
    PARENT_PATH_SHOULD_NOT_SURVIVE TILDE_PATH_SHOULD_NOT_SURVIVE \
    ABSOLUTE_TRAVERSAL_SHOULD_NOT_SURVIVE \
    BEHAVIOR_RAW_START_SHOULD_NOT_SURVIVE BEHAVIOR_RAW_READ_SHOULD_NOT_SURVIVE \
    BEHAVIOR_RAW_REREAD_SHOULD_NOT_SURVIVE BEHAVIOR_RAW_SEARCH_SHOULD_NOT_SURVIVE \
    BEHAVIOR_RAW_WRITE_SHOULD_NOT_SURVIVE BEHAVIOR_APPROVAL_ARGS_SHOULD_NOT_SURVIVE \
    BEHAVIOR_SECRET_SHOULD_NOT_SURVIVE BEHAVIOR_ARGS_SHOULD_NOT_SURVIVE \
    BEHAVIOR_ERROR_MESSAGE_SHOULD_NOT_SURVIVE BEHAVIOR_ERROR_ATTR_SHOULD_NOT_SURVIVE \
    BEHAVIOR_REQUEST_ID_SHOULD_NOT_SURVIVE BEHAVIOR_COMPACTION_DETAILS_SHOULD_NOT_SURVIVE \
    BEHAVIOR_SKILL_NAME_SHOULD_NOT_SURVIVE BEHAVIOR_SKILL_IDENTIFIER_SHOULD_NOT_SURVIVE \
    BEHAVIOR_SUBAGENT_DETAILS_SHOULD_NOT_SURVIVE BEHAVIOR_AGENT_ID_SHOULD_NOT_SURVIVE \
    BEHAVIOR_INVALID_VALUES_SHOULD_NOT_SURVIVE CODEX_BEHAVIOR_START_SHOULD_NOT_SURVIVE \
    CODEX_BEHAVIOR_READ_SHOULD_NOT_SURVIVE CODEX_BEHAVIOR_WRITE_SHOULD_NOT_SURVIVE \
    CODEX_BEHAVIOR_APPROVAL_ARGS_SHOULD_NOT_SURVIVE CODEX_BEHAVIOR_ARGS_SHOULD_NOT_SURVIVE \
    CODEX_BEHAVIOR_ERROR_SHOULD_NOT_SURVIVE CODEX_BEHAVIOR_ERROR_ATTR_SHOULD_NOT_SURVIVE \
    CODEX_BEHAVIOR_REQUEST_ID_SHOULD_NOT_SURVIVE CODEX_BEHAVIOR_INVALID_VALUES_SHOULD_NOT_SURVIVE \
    CODEX_BEHAVIOR_NO_START_WRITE_SHOULD_NOT_SURVIVE \
    A9b8C7d6E5f4G3h2I1j0K9l8M7n6O5p4 \
    fixture-user@example.invalid /Users/fixture-user/ /Users/a/x '~/private' 'user_id=alice' \
    'account_id=alice' 'user_account_id=alice' 'user_account_uuid=alice' \
    'organization_id=acme' \
    /private/outside/ /opt/ROOT_UNKNOWN_PREFIX_SHOULD_NOT_SURVIVE/; do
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
      | select(.source_event == "codex.conversation_starts" and (has("session_id") | not))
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
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | {stream: $result.stream, line: .}
    ] as $events
    | [
        {session: "claude-read-absolute", category: "file", operation: "read", native: "Read", confidence: "exact", detection: "dedicated_tool"},
        {session: "claude-grep", category: "search", operation: "search", native: "Grep", confidence: "exact", detection: "dedicated_tool"},
        {session: "claude-glob", category: "search", operation: "search", native: "Glob", confidence: "exact", detection: "dedicated_tool"},
        {session: "claude-edit-external", category: "edit", operation: "write", native: "Edit", confidence: "exact", detection: "dedicated_tool"},
        {session: "claude-write", category: "edit", operation: "write", native: "Write", confidence: "exact", detection: "dedicated_tool"},
        {session: "claude-bash-search", category: "search", operation: "search", native: "Bash", confidence: "heuristic", detection: "shell"},
        {session: "claude-bash-test", category: "test", operation: "test", native: "Bash", confidence: "heuristic", detection: "shell"},
        {session: "codex-exec-search", category: "search", operation: "search", native: "exec_command", confidence: "heuristic", detection: "shell"},
        {session: "codex-apply-patch", category: "edit", operation: "write", native: "apply_patch", confidence: "exact", detection: "dedicated_tool"},
        {session: "codex-mcp", category: "mcp", operation: "execute", native: "mcp", confidence: "exact", detection: "mcp"},
        {session: "codex-web", category: "web", operation: "search", native: "web", confidence: "exact", detection: "web"},
        {session: "codex-skill", category: "skill", operation: "execute", native: "skill", confidence: "exact", detection: "skill"},
        {session: "codex-subagent", category: "subagent", operation: "execute", native: "subagent", confidence: "exact", detection: "subagent"}
      ] as $expected
    | all($expected[];
        . as $want
        | any($events[];
            .line.session_id == $want.session
            and .stream.event_kind == "tool_activity"
            and .stream.tool_category == $want.category
            and .line.operation == $want.operation
            and .line.tool_native == $want.native
            and .line.reference_confidence == $want.confidence
            and .line.detection_source == $want.detection
          )
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: tool mapping matrixが共通category/operation/confidence/detectionへ正規化されません' >&2
    jq -c '[
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^(claude-(read|grep|glob|edit|write|bash)|codex-(exec|apply|mcp|web|skill|subagent))"))
      | {stream: $result.stream, line: .}
    ]' "$result_file" >&2
    return 1
  fi

  if ! jq -e '
    any(.data.result[];
      . as $result
      | any($result.values[]?[1];
        (fromjson | select(.session_id == "claude-tool-spoof")) as $line
        | ($result.stream | has("event_kind") | not)
          and ($result.stream | has("tool_category") | not)
          and ($line | has("operation") | not)
          and ($line | has("tool_native") | not)
          and ($line | has("file_path") | not)
          and ($line | has("target_paths") | not)
      )
    )
  ' "$result_file" >/dev/null; then
    echo 'NG: native tool名が閉集合外のeventがtool_activityへ分類されました' >&2
    return 1
  fi

  if ! jq -e '
    [
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | {stream: $result.stream, line: .}
    ] as $events
    | first($events[] | select(.line.session_id == "claude-read-absolute")) as $read
    | first($events[] | select(.line.session_id == "claude-bash-search")) as $bash_search
    | first($events[] | select(.line.session_id == "claude-grep")) as $grep
    | first($events[] | select(.line.session_id == "claude-edit-external")) as $external
    | first($events[] | select(.line.session_id == "claude-read-root-unknown")) as $unknown
    | first($events[] | select(.line.session_id == "claude-read-cwd")) as $cwd
    | first($events[] | select(.line.session_id == "claude-read-parent")) as $parent
    | first($events[] | select(.line.session_id == "claude-read-tilde")) as $tilde
    | first($events[] | select(.line.session_id == "claude-read-resource-root")) as $resource_root
    | first($events[] | select(.line.session_id == "claude-read-absolute-traversal")) as $absolute_traversal
    | first($events[] | select(.line.session_id == "claude-read-long-path")) as $long_path
    | first($events[] | select(.line.session_id == "claude-grep-long-pattern")) as $long_pattern
    | first($events[] | select(.line.session_id == "claude-grep-entropy")) as $entropy
    | first($events[] | select(.line.session_id == "claude-grep-email-pattern")) as $email_pattern
    | first($events[] | select(.line.session_id == "claude-glob-absolute-pattern")) as $absolute_pattern
    | first($events[] | select(.line.session_id == "claude-grep-home-pattern")) as $home_pattern
    | first($events[] | select(.line.session_id == "claude-glob-user-pattern")) as $user_pattern
    | first($events[] | select(.line.session_id == "claude-bash-complex")) as $complex
    | first($events[] | select(.line.session_id == "codex-apply-patch")) as $patch
    | first($events[] | select(.line.session_id == "codex-apply-patch-malformed")) as $malformed_patch
    | first($events[] | select(.line.session_id == "codex-apply-patch-unsafe")) as $unsafe_patch
    | first($events[] | select(.line.session_id == "codex-apply-patch-allowlist")) as $allowlist_patch
    | ($read.line.file_path == "src/lib.ts"
      and $read.line.path_scope == "workspace"
      and $read.line.workspace == "sample"
      and $read.line.workspace_basis == "repo")
      and ($bash_search.line.file_path == "src"
        and $bash_search.line.path_scope == "workspace"
        and $bash_search.line.search_pattern == null)
      and ($grep.line.file_path == "src"
        and $grep.line.path_scope == "workspace"
        and $grep.line.search_pattern == "needle")
      and ($external.line.path_scope == "external"
        and ($external.line | has("file_path") | not)
        and ($external.line | has("target_paths") | not))
      and ($unknown.line.path_scope == "unknown"
        and $unknown.line.normalization_status == "partial"
        and ($unknown.line | has("file_path") | not)
        and ($unknown.line | has("workspace") | not))
      and ($cwd.line.file_path == "src/cwd.ts"
        and $cwd.line.workspace == "sample"
        and $cwd.line.workspace_basis == "cwd")
      and ($parent.line.path_scope == "external"
        and ($parent.line | has("file_path") | not))
      and ($tilde.line.path_scope == "unknown"
        and ($tilde.line | has("file_path") | not))
      and ($resource_root.line.file_path == "src/resource.ts"
        and $resource_root.line.workspace == "sample"
        and $resource_root.line.workspace_basis == "repo")
      and ($absolute_traversal.line.path_scope == "external"
        and $absolute_traversal.line.normalization_status == "partial"
        and ($absolute_traversal.line | has("file_path") | not)
        and ($absolute_traversal.line | has("target_paths") | not))
      and ($long_path.line.normalization_status == "partial"
        and ($long_path.line | has("file_path") | not))
      and ($long_pattern.line.normalization_status == "partial"
        and ($long_pattern.line | has("search_pattern") | not))
      and ($entropy.line.search_pattern == "[REDACTED]")
      and ($email_pattern.line.search_pattern == "[REDACTED]")
      and ($absolute_pattern.line.search_pattern == "[REDACTED]")
      and ($home_pattern.line.search_pattern == "[REDACTED]")
      and ($user_pattern.line.search_pattern == "[REDACTED]")
      and ($complex.line.command_category == "search"
        and $complex.line.normalization_status == "partial"
        and ($complex.line | has("file_path") | not)
        and ($complex.line | has("search_pattern") | not))
      and ($patch.line.target_paths == [
        "src/file01.ts", "src/file02.ts", "src/file03.ts", "src/file04.ts", "src/file05.ts",
        "src/file06.ts", "src/file07.ts", "src/file08.ts", "src/file09.ts", "src/file10.ts",
        "src/file11.ts", "src/file12.ts", "src/file13.ts", "src/file14.ts", "src/file15.ts",
        "src/file16.ts", "src/file17.ts", "src/file18.ts", "src/file19.ts", "src/file20.ts"
      ]
        and $patch.line.targets_truncated == true
        and $patch.line.path_scope == "workspace"
        and $patch.line.normalization_status == "partial")
      and ($malformed_patch.line.normalization_status == "partial"
        and ($malformed_patch.line | has("target_paths") | not)
        and ($malformed_patch.line | has("targets_truncated") | not))
      and ($unsafe_patch.line.normalization_status == "partial"
        and ($unsafe_patch.line | has("target_paths") | not)
        and ($unsafe_patch.line | has("targets_truncated") | not))
      and ($allowlist_patch.line.normalization_status == "partial"
        and ($allowlist_patch.line | has("target_paths") | not)
        and ($allowlist_patch.line | has("targets_truncated") | not))
      and ([
        $events[]
        | select(.line.session_id == "claude-read-absolute" or .line.session_id == "claude-read-duplicate")
        | .line.file_path
      ] | length == 2 and unique == ["src/lib.ts"])
  ' "$result_file" >/dev/null; then
    echo 'NG: path/privacy matrix、重複read、または20件上限が一致しません' >&2
    jq -c '[
      .data.result[] as $result
      | $result.values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^(claude-(read|grep|bash|edit)|codex-apply)"))
      | {stream: $result.stream, line: .}
    ]' "$result_file" >&2
    return 1
  fi

  if ! jq -e '
    [
      .data.result[].values[]?[1]
      | fromjson
      | select(.operation != null)
    ] as $tools
    | all($tools[];
        ((.file_path // "") | length <= 512)
        and ((.file_path // "") | test("^(?:/|~)|(?:^|/)\\.\\.(?:/|$)") | not)
        and ((.search_pattern // "") | length <= 256)
        and ((.workspace // "") | test("/") | not)
        and ((.target_paths // []) | length <= 20)
        and all((.target_paths // [])[];
          length <= 512
          and test("^[A-Za-z0-9._/-]+$")
          and (test("^/|(^|/)\\.\\.(/|$)") | not)
        )
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: tool path/pattern/workspaceの長さまたはprivacy境界を超えています' >&2
    return 1
  fi

  if ! jq -e '
    [
      .data.result[].values[]?[1]
      | fromjson
      | select((.session_id // "") | test("^(codex-exec-(git|build|other)|claude-grep-secret)$"))
    ] as $lines
    | any($lines[]; .session_id == "codex-exec-git" and .command_category == "git")
      and any($lines[]; .session_id == "codex-exec-build" and .command_category == "build")
      and any($lines[]; .session_id == "codex-exec-other" and .command_category == "execute")
      and any($lines[]; .session_id == "claude-grep-secret" and .search_pattern == "[REDACTED]")
  ' "$result_file" >/dev/null; then
    echo 'NG: shell command_categoryまたは専用search patternのredactionが一致しません' >&2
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
      and any($lines[];
        .session_id == "claude-token-negative"
        and .normalization_status == "partial"
        and .usage_scope == "model_response"
        and .cached_input_tokens == 0
        and .cache_write_input_tokens == 0
        and .output_tokens == 2
        and (has("input_tokens") | not)
        and (has("logical_input_tokens") | not)
        and (has("uncached_input_tokens") | not)
        and (has("derived_total_tokens") | not)
      )
      and any($lines[];
        .session_id == "claude-token-nonnumeric"
        and .normalization_status == "partial"
        and .usage_scope == "model_response"
        and .cached_input_tokens == 1
        and .cache_write_input_tokens == 1
        and .output_tokens == 2
        and (has("input_tokens") | not)
        and (has("logical_input_tokens") | not)
        and (has("uncached_input_tokens") | not)
        and (has("derived_total_tokens") | not)
      )
      and any($lines[];
        .session_id == "claude-token-missing-output"
        and .normalization_status == "partial"
        and .usage_scope == "model_response"
        and .input_tokens == 8
        and .cached_input_tokens == 2
        and .cache_write_input_tokens == 1
        and .logical_input_tokens == 11
        and .uncached_input_tokens == 9
        and (has("output_tokens") | not)
        and (has("derived_total_tokens") | not)
      )
      and any($lines[];
        .session_id == "codex-token-cached-overflow"
        and .normalization_status == "partial"
        and .usage_scope == "model_response"
        and .input_tokens == 10
        and .output_tokens == 2
        and .logical_input_tokens == 10
        and .derived_total_tokens == 12
        and (has("cached_input_tokens") | not)
        and (has("uncached_input_tokens") | not)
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

wait_for_tokens_cache_runtime_ingestion() {
  local deadline=$((SECONDS + 60))
  local result_file="$tmp_dir/tokens-cache-ingestion.json"
  local query

  query='sum(count_over_time({schema_version="1",agent="codex",event_kind="token_usage"} | json | model=~"tokens-cache-.*" [6h]))'
  while (( SECONDS < deadline )); do
    if curl -fsS -G --data-urlencode "query=$query" \
      http://127.0.0.1:13100/loki/api/v1/query >"$result_file" \
      && jq -e '
        .status == "success"
        and (.data.result | length == 1)
        and ((.data.result[0].value[1] | tonumber) == 11)
      ' "$result_file" >/dev/null; then
      return 0
    fi
    sleep 1
  done

  echo 'NG: tokens/cache runtime fixture 11件が60秒以内にLokiへ到達しません' >&2
  printf 'Loki observed count: %s/11\n' \
    "$(jq -r '.data.result[0].value[1] // "N/A"' "$result_file" 2>/dev/null || printf 'N/A')" >&2
  curl -fsS http://127.0.0.1:18888/metrics 2>/dev/null \
    | grep -E '^otelcol_(receiver_(accepted|refused)|exporter_(sent|send_failed))_log_records' >&2 \
    || true
  cat "$result_file" >&2 || true
  show_diagnostics 60
  return 1
}

tokens_cache_query_expression() {
  local title=$1
  local ref_id=$2
  local query

  if [[ ! -f "$tokens_cache_dashboard_path" ]]; then
    echo "NG: tokens/cache dashboardが見つかりません: $tokens_cache_dashboard_path" >&2
    return 1
  fi

  query="$(jq -er --arg title "$title" --arg ref_id "$ref_id" '
    [
      .panels[]
      | select(.title == $title)
      | .targets[]
      | select(.refId == $ref_id)
      | .expr
    ]
    | if length == 1 then .[0] else error("target式が一意ではありません") end
  ' "$tokens_cache_dashboard_path")" || {
    echo "NG: tokens/cache target式を取得できません: $title/$ref_id" >&2
    return 1
  }

  query="${query//\$__range/6h}"
  query="${query//\$__interval/10m}"
  query="${query//\$agent/codex}"
  query="${query//\$client/.*}"
  query="${query//\$workspace/tokens-cache-runtime}"
  query="${query//\$originator/.*}"
  query="${query//\$session_source/.*}"
  printf '%s' "$query"
}

run_tokens_cache_query() {
  local title=$1
  local ref_id=$2
  local model=$3
  local result_file=$4
  local query

  query="$(tokens_cache_query_expression "$title" "$ref_id")"
  query="${query//\$model/$model}"

  if ! curl -sS -G --data-urlencode "query=$query" \
    http://127.0.0.1:13100/loki/api/v1/query >"$result_file"; then
    echo "NG: tokens/cache queryをLokiへ送信できません: $title/$ref_id ($model)" >&2
    return 1
  fi
  if ! jq -e '.status == "success"' "$result_file" >/dev/null; then
    echo "NG: tokens/cache queryをLoki 3.3.2が実行できません: $title/$ref_id ($model)" >&2
    cat "$result_file" >&2
    return 1
  fi
}

assert_tokens_cache_value() {
  local assertion_name=$1
  local title=$2
  local ref_id=$3
  local model=$4
  local expected=$5
  local result_file="$tmp_dir/tokens-cache-value-${assertion_name}.json"

  run_tokens_cache_query "$title" "$ref_id" "$model" "$result_file"
  if ! jq -e --argjson expected "$expected" '
    [
      .data.result[]
      | select(.metric.agent == "codex")
      | .value[1]
      | tonumber
    ] as $values
    | ($values | length == 1)
      and ($values[0] >= ($expected - 0.000001))
      and ($values[0] <= ($expected + 0.000001))
  ' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: expected $expected" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_tokens_cache_na() {
  local assertion_name=$1
  local title=$2
  local ref_id=$3
  local model=$4
  local result_file="$tmp_dir/tokens-cache-na-${assertion_name}.json"

  run_tokens_cache_query "$title" "$ref_id" "$model" "$result_file"
  if ! jq -e '.data.result | length == 0' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: expected N/A" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_tokens_cache_retransmit_streams() {
  local result_file="$tmp_dir/tokens-cache-retransmit-streams.json"
  local query

  query='{schema_version="1",agent="codex",event_kind="token_usage"} | json | model="tokens-cache-valid"'
  curl -fsS -G \
    --data-urlencode "query=$query" \
    --data-urlencode "start=$tokens_cache_query_start" \
    --data-urlencode "end=$tokens_cache_query_end" \
    --data-urlencode 'direction=forward' \
    --data-urlencode 'limit=100' \
    http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file"

  if ! jq -e '
    [
      .data.result[] as $result
      | $result.values[]?
      | {
          client: $result.stream.client,
          line: (.[1] | fromjson)
        }
      | select(.line.model == "tokens-cache-valid")
      | {client, event_id: .line.event_id}
    ] as $events
    | ($events | length == 4)
      and (($events | map(.event_id) | unique | length) == 3)
      and ([
        $events
        | group_by(.event_id)[]
        | select(
            length == 2
            and ([.[].client] | unique | sort) == ["cli", "desktop"]
          )
      ] | length == 1)
  ' "$result_file" >/dev/null; then
    echo 'NG: 同一event_id再送が別timestamp・別indexed streamのfixtureになっていません' >&2
    jq -c '[.data.result[] | {stream, values}]' "$result_file" >&2
    return 1
  fi
}

assert_tokens_cache_dashboard_runtime() {
  assert_tokens_cache_retransmit_streams

  assert_tokens_cache_value \
    'logical-input-deduplicated' 'Logical Input Tokens' A 'tokens-cache-valid' 200
  assert_tokens_cache_value \
    'cache-read-ratio-of-sums' 'Cache Read Ratio' A 'tokens-cache-valid' 35
  assert_tokens_cache_value \
    'cache-utilization-complete' 'Cache利用応答率' A 'tokens-cache-valid' 100
  assert_tokens_cache_value \
    'cache-reuse-complete' 'Cache Reuse Factor' A 'tokens-cache-valid' 3.5

  assert_tokens_cache_value \
    'cache-read-explicit-zero' 'Cache Read Ratio' A 'tokens-cache-zero' 0
  assert_tokens_cache_value \
    'cache-utilization-explicit-zero' 'Cache利用応答率' A 'tokens-cache-zero' 0
  assert_tokens_cache_na \
    'cache-read-missing-field' 'Cache Read Ratio' A 'tokens-cache-missing'
  assert_tokens_cache_na \
    'cache-utilization-missing-field' 'Cache利用応答率' A 'tokens-cache-missing'

  assert_tokens_cache_value \
    'warm-complete' 'Warm Response Cache Read Ratio' A 'tokens-cache-valid' 50
  assert_tokens_cache_na \
    'warm-one-response' 'Warm Response Cache Read Ratio' A 'tokens-cache-zero'
  assert_tokens_cache_na \
    'warm-zero-denominator' 'Warm Response Cache Read Ratio' A 'tokens-cache-denominator-zero'
  assert_tokens_cache_na \
    'warm-timestamp-tie' 'Warm Response Cache Read Ratio' A 'tokens-cache-tie'
  assert_tokens_cache_na \
    'warm-missing-field' 'Warm Response Cache Read Ratio' A 'tokens-cache-missing'

  assert_tokens_cache_value \
    'warm-quality-one-response' 'Reported / Derived Total差分' F 'tokens-cache-zero' 1
  assert_tokens_cache_value \
    'warm-quality-zero-denominator' 'Reported / Derived Total差分' G 'tokens-cache-denominator-zero' 1
  assert_tokens_cache_value \
    'warm-quality-timestamp-tie' 'Reported / Derived Total差分' H 'tokens-cache-tie' 1
  assert_tokens_cache_value \
    'warm-quality-missing-field' 'Reported / Derived Total差分' I 'tokens-cache-missing' 1
}

run_tokens_cache_runtime_test() {
  local fixture_file="$tmp_dir/tokens-cache-runtime.json"

  render_tokens_cache_runtime_fixture \
    tests/fixtures/tokens-cache-runtime.json "$fixture_file"
  curl -fsS -H 'Content-Type: application/json' \
    --data-binary @"$fixture_file" \
    http://127.0.0.1:14318/v1/logs >/dev/null
  wait_for_tokens_cache_runtime_ingestion
  assert_tokens_cache_dashboard_runtime
  echo 'tokens/cache dashboard runtime test: OK'
}

render_session_health_runtime_fixture() {
  local source_file=$1
  local rendered_file=$2
  local base_seconds

  base_seconds="$(date +%s)"
  jq --arg base "$base_seconds" '
    .events
    | group_by(.stream)
    | {
        streams: map({
          stream: .[0].stream,
          values: map([
            (((($base | tonumber) + .offset) | floor | tostring) + "000000000"),
            (.line | tojson)
          ])
        })
      }
  ' "$source_file" >"$rendered_file"
}

validate_session_health_runtime_fixture() {
  local source_file=$1

  if ! jq -e '
    (.events | length == 20)
    and ([.events[].line.event_id] | unique | length == 19)
    and all(.events[];
      (.line.event_id | type == "string" and test("^[0-9a-f]{64}$"))
      and (.line.session_id | type == "string" and length > 0 and length <= 256)
      and ((.stream | keys) - ["agent", "client", "event_kind", "tool_category", "success", "schema_version"] | length == 0)
      and (.stream | has("session_id") | not)
      and .stream.schema_version == .line.schema_version
      and .stream.agent == .line.agent
      and .stream.client == .line.client
      and .stream.event_kind == .line.event_kind
      and ((.stream | has("tool_category")) == (.line | has("tool_category")))
      and ((.stream | has("success")) == (.line | has("success")))
      and (if .stream.tool_category != null then .stream.tool_category == .line.tool_category else true end)
      and (if .stream.success != null then .stream.success == (.line.success | tostring) else true end)
    )
  ' "$source_file" >/dev/null; then
    echo 'NG: session/health runtime fixtureがevent_id/session/Loki label境界に適合しません' >&2
    return 1
  fi
}

assert_session_health_fixture_guard() {
  local source_file=$1
  local malformed_file="$tmp_dir/session-health-malformed.json"

  jq '(.events[] | select(.stream.tool_category != null) | .stream.tool_category) = "mismatch"' \
    "$source_file" >"$malformed_file"
  if validate_session_health_runtime_fixture "$malformed_file" >/dev/null 2>&1; then
    echo 'NG: session/health fixture guardがindexed tool_categoryとbodyの不一致を拒否しません' >&2
    return 1
  fi

  jq '(.events[] | select(.stream.success != null) | .stream.success) = "false"' \
    "$source_file" >"$malformed_file"
  if validate_session_health_runtime_fixture "$malformed_file" >/dev/null 2>&1; then
    echo 'NG: session/health fixture guardがindexed successとbodyの不一致を拒否しません' >&2
    return 1
  fi

  jq 'del(.events[0].line.session_id)' "$source_file" >"$malformed_file"
  if validate_session_health_runtime_fixture "$malformed_file" >/dev/null 2>&1; then
    echo 'NG: session/health fixture guardがbody session_id欠損を拒否しません' >&2
    return 1
  fi
}

wait_for_session_health_runtime_ingestion() {
  local deadline=$((SECONDS + 30))
  local result_file="$tmp_dir/session-health-ingestion.json"
  local query

  query='sum(count_over_time({schema_version="1"} | json | workspace="task9-bench" [5m]))'
  while (( SECONDS < deadline )); do
    if curl -fsS -G --data-urlencode "query=$query" \
      http://127.0.0.1:13100/loki/api/v1/query >"$result_file" \
      && jq -e '
        .status == "success"
        and (.data.result | length == 1)
        and ((.data.result[0].value[1] | tonumber) == 20)
      ' "$result_file" >/dev/null; then
      return 0
    fi
    sleep 1
  done

  echo 'NG: session/health runtime fixture 20件が30秒以内にLokiへ到達しません' >&2
  cat "$result_file" >&2 || true
  return 1
}

session_health_loki_expression() {
  local dashboard_path=$1
  local title=$2
  local ref_id=$3
  local claude_session_regex="${4-task9-claude-selected}"
  local claude_fallback_regex="${5-}"
  local codex_session_regex="${6-task9-codex-selected}"
  local codex_fallback_regex="${7-}"
  local workspace_regex="${8-task9-bench}"
  local query

  query="$(jq -er --arg title "$title" --arg ref_id "$ref_id" '
    [
      .panels[]
      | select(.title == $title)
      | .targets[]
      | select(.refId == $ref_id)
      | .expr
    ]
    | if length == 1 then .[0] else error("target式が一意ではありません") end
  ' "$dashboard_path")" || {
    echo "NG: session/health target式を取得できません: $title/$ref_id" >&2
    return 1
  }

  query="${query//\$__range/5m}"
  query="${query//\$__interval/1m}"
  query="${query//\$agent/.*}"
  query="${query//\$client/.*}"
  query="${query//\$workspace/$workspace_regex}"
  query="${query//\$model/.*}"
  query="${query//\$originator/.*}"
  query="${query//\$session_source/.*}"
  query="${query//\$approval_policy/.*}"
  query="${query//\$sandbox_policy/.*}"
  query="${query//'${claude_session_id:regex}'/$claude_session_regex}"
  query="${query//'${codex_session_id:regex}'/$codex_session_regex}"
  query="${query//'${claude_session_fallback:regex}'/$claude_fallback_regex}"
  query="${query//'${codex_session_fallback:regex}'/$codex_fallback_regex}"
  query="${query//\$claude_session_id/$claude_session_regex}"
  query="${query//\$codex_session_id/$codex_session_regex}"
  query="${query//\$claude_session_fallback/$claude_fallback_regex}"
  query="${query//\$codex_session_fallback/$codex_fallback_regex}"
  printf '%s' "$query"
}

run_session_health_loki_query() {
  local dashboard_path=$1
  local title=$2
  local ref_id=$3
  local result_file=$4
  local query

  query="$(session_health_loki_expression "$dashboard_path" "$title" "$ref_id" "${5-task9-claude-selected}" "${6-}" "${7-task9-codex-selected}" "${8-}" "${9-task9-bench}")"
  if ! curl -sS -G --data-urlencode "query=$query" \
    http://127.0.0.1:13100/loki/api/v1/query >"$result_file"; then
    echo "NG: session/health queryをLokiへ送信できません: $title/$ref_id" >&2
    return 1
  fi
  if ! jq -e '.status == "success"' "$result_file" >/dev/null; then
    echo "NG: session/health queryをLoki 3.3.2が実行できません: $title/$ref_id" >&2
    cat "$result_file" >&2
    printf '\nquery=%s\n' "$query" >&2
    return 1
  fi
}

assert_session_health_loki_parser() {
  local dashboard_path
  local result_file="$tmp_dir/session-health-loki-parser.json"
  local title
  local ref_id

  for dashboard_path in "$session_comparison_dashboard_path" "$telemetry_health_dashboard_path"; do
    while IFS=$'\t' read -r title ref_id; do
      run_session_health_loki_query "$dashboard_path" "$title" "$ref_id" "$result_file"
    done < <(jq -r '
      .panels[]
      | select(.datasource.uid == "loki")
      | .title as $title
      | .targets[]
      | [$title, .refId]
      | @tsv
    ' "$dashboard_path")
  done

  echo 'session/health Loki query parser: OK'
}

assert_session_health_legacy_loki_parser() {
  local query_file="$tmp_dir/session-health-legacy-queries.tsv"
  local result_file="$tmp_dir/session-health-legacy-parser.json"
  local title
  local ref_id
  local query
  local query_start_nanos
  local query_end_nanos

  query_start_nanos="$(( $(date +%s) - 300 ))000000000"
  query_end_nanos="$(( $(date +%s) + 300 ))000000000"
  jq -r '
    .panels[]
    | select(.datasource.uid == "loki")
    | .title as $title
    | .targets[]
    | select(.expr | contains("schema_version=\"1\""))
    | [$title, .refId, .expr]
    | @tsv
  ' "$legacy_tools_dashboard_path" >"$query_file"

  while IFS=$'\t' read -r title ref_id query; do
    query="${query//\$__range/5m}"
    query="${query//\$__interval/1m}"
    if ! curl -sS -G \
      --data-urlencode "query=$query" \
      --data-urlencode "start=$query_start_nanos" \
      --data-urlencode "end=$query_end_nanos" \
      --data-urlencode 'direction=forward' \
      --data-urlencode 'limit=100' \
      http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file" \
      || ! jq -e '.status == "success"' "$result_file" >/dev/null; then
      echo "NG: legacy新schema queryをLoki 3.3.2が実行できません: $title/$ref_id" >&2
      cat "$result_file" >&2 || true
      printf '\nquery=%s\n' "$query" >&2
      return 1
    fi
  done <"$query_file"

  echo 'legacy dual-schema Loki query parser: OK'
}

assert_session_health_legacy_range_value() {
  local assertion_name=$1
  local title=$2
  local ref_id=$3
  local expected=$4
  local result_file="$tmp_dir/session-health-legacy-value-${assertion_name}.json"
  local query
  local query_start_nanos
  local query_end_nanos

  query="$(jq -er --arg title "$title" --arg ref_id "$ref_id" '
    [.panels[] | select(.title == $title) | .targets[] | select(.refId == $ref_id) | .expr]
    | if length == 1 then .[0] else error("target式が一意ではありません") end
  ' "$legacy_tools_dashboard_path")"
  query="${query//\$__range/5m}"
  query="${query//\$__interval/1m}"
  query_start_nanos="$(( $(date +%s) - 300 ))000000000"
  query_end_nanos="$(( $(date +%s) + 300 ))000000000"

  if ! curl -sS -G \
    --data-urlencode "query=$query" \
    --data-urlencode "start=$query_start_nanos" \
    --data-urlencode "end=$query_end_nanos" \
    --data-urlencode 'step=1' \
    http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file" \
    || ! jq -e '.status == "success"' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: legacy query_rangeを実行できません" >&2
    cat "$result_file" >&2 || true
    printf '\nquery=%s\n' "$query" >&2
    return 1
  fi

  if ! jq -e --argjson expected "$expected" '
    [.data.result[].values[]?[1] | tonumber] as $values
    | ($values | length > 0) and (($values | max) == $expected)
  ' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: query_range max expected $expected" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_session_health_legacy_runtime_values() {
  assert_session_health_legacy_range_value \
    legacy-api-refusal "API エラー / 拒否 (Loki)" D 1
  assert_session_health_legacy_range_value \
    legacy-tool-failure "ツール別 失敗回数 (期間)" B 1
  echo 'legacy dual-schema Loki query_range values: OK'
}

assert_session_health_loki_value() {
  local assertion_name=$1
  local dashboard_path=$2
  local title=$3
  local ref_id=$4
  local expected=$5
  local result_file="$tmp_dir/session-health-value-${assertion_name}.json"

  run_session_health_loki_query "$dashboard_path" "$title" "$ref_id" "$result_file" \
    "${6-task9-claude-selected}" "${7-}" "${8-task9-codex-selected}" "${9-}" "${10-task9-bench}"
  if ! jq -e --argjson expected "$expected" '
    [.data.result[].value[1] | tonumber] as $values
    | ($values | length > 0)
      and (($values | add) >= ($expected - 0.000001))
      and (($values | add) <= ($expected + 0.000001))
  ' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: expected $expected" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_session_health_loki_na() {
  local assertion_name=$1
  local dashboard_path=$2
  local title=$3
  local ref_id=$4
  local workspace=$5
  local result_file="$tmp_dir/session-health-na-${assertion_name}.json"

  run_session_health_loki_query "$dashboard_path" "$title" "$ref_id" "$result_file" \
    task9-claude-selected '' task9-codex-selected '' "$workspace"
  if ! jq -e '.data.result | length == 0' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: expected N/A（seriesなし）" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_session_health_loki_agent_value() {
  local assertion_name=$1
  local title=$2
  local ref_id=$3
  local agent=$4
  local expected=$5
  local result_file="$tmp_dir/session-health-agent-${assertion_name}.json"

  run_session_health_loki_query "$telemetry_health_dashboard_path" "$title" "$ref_id" "$result_file"
  if ! jq -e --arg agent "$agent" --argjson expected "$expected" '
    [.data.result[] | select(.metric.agent == $agent) | .value[1] | tonumber] as $values
    | ($values | length == 1) and (($values[0] - $expected) | fabs < 0.000001)
  ' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: agent=$agent expected $expected" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_session_health_loki_agent_client_value() {
  local assertion_name=$1
  local title=$2
  local ref_id=$3
  local agent=$4
  local client=$5
  local expected=$6
  local result_file="$tmp_dir/session-health-agent-client-${assertion_name}.json"

  run_session_health_loki_query "$telemetry_health_dashboard_path" "$title" "$ref_id" "$result_file"
  if ! jq -e --arg agent "$agent" --arg client "$client" --argjson expected "$expected" '
    [.data.result[] | select(.metric.agent == $agent and .metric.client == $client) | .value[1] | tonumber] as $values
    | ($values | length == 1) and (($values[0] - $expected) | fabs < 0.000001)
  ' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: agent=$agent client=$client expected $expected" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_session_comparison_runtime_values() {
  assert_session_health_loki_value \
    selected-claude-response "$session_comparison_dashboard_path" "Model responses" A 1
  assert_session_health_loki_value \
    selected-codex-response "$session_comparison_dashboard_path" "Model responses" B 1
  assert_session_health_loki_value \
    selected-claude-logical-input "$session_comparison_dashboard_path" "Logical input tokens" A 100
  assert_session_health_loki_value \
    selected-codex-logical-input "$session_comparison_dashboard_path" "Logical input tokens" B 200
  assert_session_health_loki_value \
    fallback-opaque-claude-logical-input "$session_comparison_dashboard_path" "Logical input tokens" A 55 \
    '' 'task9-claude-manual[.][[]x[]][+][(]42[)]' task9-codex-selected '' task9-bench
  assert_session_health_loki_value \
    fallback-codex-logical-input "$session_comparison_dashboard_path" "Logical input tokens" B 800 \
    task9-claude-selected '' '' task9-codex-outside task9-bench
  assert_session_health_loki_value \
    health-partial "$telemetry_health_dashboard_path" "Partial normalization" A 2
  assert_session_health_loki_agent_value \
    health-token-missing-derived "Token derivation errors" A codex 1
  assert_session_health_loki_agent_client_value \
    health-partial-observed-zero "Partial normalization" A claude_code cli 0
  assert_session_health_loki_agent_client_value \
    health-unknown-observed-zero "Unknown event / client" A claude_code cli 0
  assert_session_health_loki_agent_value \
    health-token-observed-zero "Token derivation errors" A claude_code 0
  assert_session_health_loki_value \
    health-token-mismatch "$telemetry_health_dashboard_path" "Token derivation errors" B 1
  assert_session_health_loki_agent_value \
    health-token-mismatch-observed-zero "Token derivation errors" B claude_code 0
  assert_session_health_loki_na \
    health-partial-unobserved "$telemetry_health_dashboard_path" "Partial normalization" A task9-unobserved
  assert_session_health_loki_na \
    health-unknown-unobserved "$telemetry_health_dashboard_path" "Unknown event / client" A task9-unobserved
  assert_session_health_loki_na \
    health-token-unobserved "$telemetry_health_dashboard_path" "Token derivation errors" A task9-unobserved
  assert_session_health_loki_na \
    health-token-turn-not-model-response "$telemetry_health_dashboard_path" "Token derivation errors" A task9-turn-only
  assert_session_health_loki_value \
    candidate-precedence-claude-logical-input "$session_comparison_dashboard_path" "Logical input tokens" A 100 \
    task9-claude-selected 'task9-claude-manual[.][[]x[]][+][(]42[)]' task9-codex-selected '' task9-bench
  assert_session_health_loki_value \
    candidate-precedence-codex-logical-input "$session_comparison_dashboard_path" "Logical input tokens" B 200 \
    task9-claude-selected '' task9-codex-selected task9-codex-outside task9-bench

  echo 'session/health Loki runtime values: OK'
}

assert_session_comparison_both_empty_na() {
  local claude_result_file="$tmp_dir/session-both-empty-claude.json"
  local codex_result_file="$tmp_dir/session-both-empty-codex.json"
  local claude_value
  local codex_value

  run_session_health_loki_query \
    "$session_comparison_dashboard_path" "Logical input tokens" A "$claude_result_file" \
    '' '' '' '' task9-bench
  run_session_health_loki_query \
    "$session_comparison_dashboard_path" "Logical input tokens" B "$codex_result_file" \
    '' '' '' '' task9-bench

  if jq -e '.data.result | length == 0' "$claude_result_file" >/dev/null \
    && jq -e '.data.result | length == 0' "$codex_result_file" >/dev/null; then
    echo 'session comparison both-empty N/A: OK'
    return 0
  fi

  claude_value="$(jq -r 'if (.data.result | length) == 0 then "N/A" else ([.data.result[].value[1] | tonumber] | add | tostring) end' "$claude_result_file")"
  codex_value="$(jq -r 'if (.data.result | length) == 0 then "N/A" else ([.data.result[].value[1] | tonumber] | add | tostring) end' "$codex_result_file")"
  echo "NG: candidate/fallback両方空がN/Aではありません: Claude Code=$claude_value Codex=$codex_value" >&2
  return 1
}

assert_session_selection_query_stats() {
  local result_file="$tmp_dir/session-selection-query-stats.json"
  local summary

  run_session_health_loki_query \
    "$session_comparison_dashboard_path" "Logical input tokens" A "$result_file" \
    task9-claude-selected 'task9-claude-manual[.][[]x[]][+][(]42[)]' \
    task9-codex-selected '' task9-bench
  if ! jq -e '
    (.data.stats.summary.execTime | type == "number" and . <= 10)
    and (.data.stats.summary.totalBytesProcessed | type == "number" and . <= 5242880)
  ' "$result_file" >/dev/null; then
    echo 'NG: candidate-precedence queryが隔離fixtureの実行上限10秒/5MiBを超えました' >&2
    jq -c '.data.stats.summary' "$result_file" >&2 || true
    return 1
  fi
  summary="$(jq -r '.data.stats.summary | "execTime=\(.execTime)s totalBytesProcessed=\(.totalBytesProcessed)"' "$result_file")"
  echo "session selection Loki query stats: OK ($summary)"
}

start_session_health_prometheus() {
  local deadline=$((SECONDS + 60))
  local ready_file="$tmp_dir/session-health-prometheus-ready.txt"
  local fixture_flags=()
  if [[ $# -eq 1 ]]; then
    fixture_flags=(--user 0 -v "$1:/prometheus")
  fi

  docker rm -f "$prometheus_test_container" >/dev/null 2>&1 || true
  docker run --rm -d \
    --name "$prometheus_test_container" \
    --network cc-telemetry-test_default \
    --network-alias prometheus \
    -p 127.0.0.1:13090:9090 \
    -v "$PWD/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro" \
    ${fixture_flags[@]+"${fixture_flags[@]}"} \
    "${PROMETHEUS_IMAGE:-prom/prometheus:v3.1.0}" \
    --config.file=/etc/prometheus/prometheus.yml \
    --storage.tsdb.path=/prometheus >/dev/null

  while (( SECONDS < deadline )); do
    if curl -fsS http://127.0.0.1:13090/-/ready >"$ready_file" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done

  echo 'NG: session/health用Prometheus 3.1.0が60秒以内にreadyになりません' >&2
  docker logs "$prometheus_test_container" >&2 || true
  return 1
}

assert_receiver_health_boundaries() {
  local start="$(($(date +%s) - 240))"
  local tsdb="$tmp_dir/health-gap-tsdb"
  mkdir "$tsdb"
  python3 -IB tests/omp-ingestion.py --print-health-gap-fixture "$start" >"$tmp_dir/health-gap.prom"
  docker run --rm --network none --user 0 -v "$tmp_dir:/fixture" --entrypoint /bin/promtool \
    "${PROMETHEUS_IMAGE:-prom/prometheus:v3.1.0}" \
    tsdb create-blocks-from openmetrics /fixture/health-gap.prom /fixture/health-gap-tsdb >/dev/null
  start_session_health_prometheus "$tsdb"
  python3 -IB tests/omp-ingestion.py --health-gap-only "$start" SP08
  python3 -IB tests/omp-ingestion.py --health-gap-only "$start" SP13
  python3 -IB tests/omp-ingestion.py --health-gap-only "$start" Q14-R2
  python3 -IB tests/omp-ingestion.py --collector-refusals-only
}

assert_stored_privacy_metadata() {
  # The probe deliberately stores violations, so it needs a separate empty Loki.
  docker run --rm -d --name "$privacy_loki_test_container" \
    --network cc-telemetry-test_default -p 127.0.0.1::3100 -v /loki \
    -v "$PWD/loki/config.yaml:/etc/loki/config.yaml:ro" \
    "${LOKI_IMAGE:-grafana/loki:3.3.2}" -config.file=/etc/loki/config.yaml >/dev/null
  local url="http://$(docker port "$privacy_loki_test_container" 3100/tcp)"
  local deadline=$((SECONDS + 25))
  while (( SECONDS < deadline )); do
    if curl -fsS --max-time 1 "$url/ready" >/dev/null 2>&1; then
      python3 -IB tests/omp-privacy.py "$url"
      return
    fi
    sleep 1
  done
  echo 'NG: isolated Loki for privacy metadata did not become ready' >&2
  return 1
}

wait_for_session_health_component_targets() {
  local deadline=$((SECONDS + 60))
  local targets_file="$tmp_dir/session-health-targets.json"

  while (( SECONDS < deadline )); do
    if curl -fsS http://127.0.0.1:13090/api/v1/targets >"$targets_file" 2>/dev/null \
      && jq -e '
        [.data.activeTargets[] | select(.health == "up") | .labels.job] as $jobs
        | all(["otel-collector", "otel-collector-internal", "loki", "prometheus"][]; . as $job | $jobs | index($job) != null)
      ' "$targets_file" >/dev/null; then
      echo 'session/health Prometheus component targets: OK'
      return 0
    fi
    sleep 1
  done

  echo 'NG: 隔離Prometheusに4つのhealthy component targetがありません' >&2
  jq -c '[.data.activeTargets[]? | {job: .labels.job, health, lastError, scrapeUrl}]' "$targets_file" >&2 || true
  return 1
}

wait_for_session_health_counter_samples() {
  local deadline=$((SECONDS + 60))
  local result_file="$tmp_dir/session-health-counter-samples.json"
  local query='count_over_time(otelcol_receiver_accepted_log_records{receiver="otlp"}[30s])'

  while (( SECONDS < deadline )); do
    if curl -fsS -G --data-urlencode "query=$query" \
      http://127.0.0.1:13090/api/v1/query >"$result_file" 2>/dev/null \
      && jq -e '
        (.data.result | length > 0)
        and any(.data.result[]; (.value[1] | tonumber) >= 2)
      ' "$result_file" >/dev/null; then
      return 0
    fi
    sleep 1
  done

  echo 'NG: counter期間差検証に必要な安定2 sampleを60秒以内に観測できません' >&2
  cat "$result_file" >&2 || true
  return 1
}

run_session_health_prometheus_query() {
  local title=$1
  local ref_id=$2
  local result_file=$3
  local range="${4-5m}"
  local query

  query="$(jq -er --arg title "$title" --arg ref_id "$ref_id" '
    [
      .panels[]
      | select(.title == $title and .datasource.uid == "prometheus")
      | .targets[]
      | select(.refId == $ref_id)
      | .expr
    ]
    | if length == 1 then .[0] else error("target式が一意ではありません") end
  ' "$telemetry_health_dashboard_path")" || {
    echo "NG: Telemetry Health PromQLを取得できません: $title/$ref_id" >&2
    return 1
  }
  query="${query//\$__range/$range}"
  query="${query//\$__interval/1m}"
  query="${query//\$\{__from\}/$(( ($(date +%s) - 3600) * 1000 ))}"

  if ! curl -sS -G --data-urlencode "query=$query" \
    http://127.0.0.1:13090/api/v1/query >"$result_file" \
    || ! jq -e '.status == "success"' "$result_file" >/dev/null; then
    echo "NG: Telemetry Health PromQLをPrometheus 3.1.0が実行できません: $title/$ref_id" >&2
    cat "$result_file" >&2 || true
    printf '\nquery=%s\n' "$query" >&2
    return 1
  fi
}

assert_session_health_prometheus_runtime() {
  local result_file="$tmp_dir/session-health-prometheus-query.json"
  local title
  local ref_id

  while IFS=$'\t' read -r title ref_id; do
    run_session_health_prometheus_query "$title" "$ref_id" "$result_file"
    if ! jq -e '.data.result | length > 0' "$result_file" >/dev/null; then
      echo "NG: Telemetry Healthの実Collector/component seriesが未観測です: $title/$ref_id" >&2
      jq -c '.data.result' "$result_file" >&2
      return 1
    fi
  done < <(jq -r '
    .panels[]
    | select(.datasource.uid == "prometheus")
    | .title as $title
    | .targets[]
    | [$title, .refId]
    | @tsv
  ' "$telemetry_health_dashboard_path")

  run_session_health_prometheus_query "Queue size / capacity" B "$result_file"
  if ! jq -e '
    (.data.result | length == 1)
    and ((.data.result[0].value[1] | tonumber) == 5000)
  ' "$result_file" >/dev/null; then
    echo 'NG: 実Collector queue capacityが5000ではありません' >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi

  run_session_health_prometheus_query "Accepted / refused records" A "$result_file" 30s
  if ! jq -e '
    (.data.result | length == 1)
    and ((.data.result[0].value[1] | tonumber) == 0)
  ' "$result_file" >/dev/null; then
    echo 'NG: Accepted counterが直近30秒の増分0ではなく累積currentを返しました' >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
  if ! curl -fsS -G \
    --data-urlencode 'query=sum(otelcol_receiver_accepted_log_records{receiver="otlp"})' \
    http://127.0.0.1:13090/api/v1/query >"$result_file" \
    || ! jq -e '
      (.data.result | length == 1)
      and ((.data.result[0].value[1] | tonumber) > 0)
    ' "$result_file" >/dev/null; then
    echo 'NG: counter期間差の対照となる累積Accepted currentが正ではありません' >&2
    jq -c '.data.result' "$result_file" >&2 || true
    return 1
  fi

  run_session_health_prometheus_query "Component health" A "$result_file"
  if ! jq -e '
    (.data.result | length == 4)
    and all(.data.result[]; (.value[1] | tonumber) == 1)
  ' "$result_file" >/dev/null; then
    echo 'NG: component healthが4つのUp=1 seriesを返しません' >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi

  echo 'session/health Prometheus API runtime values: OK'
}

run_session_health_runtime_test() {
  local loki_fixture="$tmp_dir/session-health-runtime.json"
  local collector_fixture="$tmp_dir/session-health-collector.json"

  if [[ ! -f "$session_comparison_dashboard_path" || ! -f "$telemetry_health_dashboard_path" ]]; then
    echo 'NG: session/health runtime test対象dashboardがありません' >&2
    return 1
  fi

  validate_session_health_runtime_fixture tests/fixtures/session-health-runtime.json
  assert_session_health_fixture_guard tests/fixtures/session-health-runtime.json
  render_session_health_runtime_fixture tests/fixtures/session-health-runtime.json "$loki_fixture"
  curl -fsS -H 'Content-Type: application/json' \
    --data-binary @"$loki_fixture" \
    http://127.0.0.1:13100/loki/api/v1/push >/dev/null

  render_fixture tests/fixtures/claude-logs.json "$collector_fixture"
  curl -fsS -H 'Content-Type: application/json' \
    --data-binary @"$collector_fixture" \
    http://127.0.0.1:14318/v1/logs >/dev/null

  wait_for_session_health_runtime_ingestion
  assert_session_health_loki_parser
  assert_session_comparison_both_empty_na
  start_session_health_prometheus
  wait_for_session_health_component_targets
  wait_for_session_health_counter_samples
  assert_session_health_prometheus_runtime
  python3 tests/omp-ingestion.py --health-only
  python3 tests/omp-ingestion.py --receipt-time-only
  assert_session_health_legacy_loki_parser
  assert_session_comparison_runtime_values
  assert_session_selection_query_stats
  assert_session_health_legacy_runtime_values
  assert_behavior_grafana_provisioning
  docker rm -f "$prometheus_test_container" >/dev/null
  echo 'session/health dashboard runtime test: OK'
}

run_overview_query() {
  local title=$1
  local agent=$2
  local client=$3
  local workspace=$4
  local model=$5
  local originator=$6
  local session_source=$7
  local result_file=$8
  local query

  query="$(jq -er --arg title "$title" '
    .panels[]
    | select(.title == $title)
    | .targets[0].expr
  ' grafana/provisioning/dashboards/agent-comparison/overview.json)"
  query="${query//\$__interval/10m}"
  query="${query//\$__range/10m}"
  query="${query//\$agent/$agent}"
  query="${query//\$client/$client}"
  query="${query//\$workspace/$workspace}"
  query="${query//\$model/$model}"
  query="${query//\$originator/$originator}"
  query="${query//\$session_source/$session_source}"

  curl -fsS -G --data-urlencode "query=$query" \
    http://127.0.0.1:13100/loki/api/v1/query >"$result_file"
  if ! jq -e '.status == "success"' "$result_file" >/dev/null; then
    echo "NG: overview queryをLokiが実行できません: $title" >&2
    cat "$result_file" >&2
    return 1
  fi
}

assert_overview_query_contract() {
  local observed_file="$tmp_dir/dashboard-observed.json"
  local codex_observed_file="$tmp_dir/dashboard-observed-codex.json"
  local failure_cli_file="$tmp_dir/dashboard-failure-cli.json"
  local failure_desktop_file="$tmp_dir/dashboard-failure-desktop.json"
  local failure_ide_file="$tmp_dir/dashboard-failure-ide.json"
  local duration_file="$tmp_dir/dashboard-duration.json"

  run_overview_query "観測セッション" "claude_code" "cli" \
    "comparison-bench" "claude-3-7-sonnet" "cli" "cli" "$observed_file"
  if ! jq -e '
    any(.data.result[];
      .metric.agent == "claude_code" and (.["value"][1] | tonumber) == 1
    )
  ' "$observed_file" >/dev/null; then
    echo 'NG: common field完全一致filterでClaudeの同一session eventが保持されません' >&2
    cat "$observed_file" >&2
    return 1
  fi

  run_overview_query "観測セッション" "codex" "cli" \
    "comparison-bench" "gpt-5.6-sol" "codex_cli_rs" "cli" "$codex_observed_file"
  if ! jq -e '
    any(.data.result[];
      .metric.agent == "codex" and (.["value"][1] | tonumber) == 1
    )
  ' "$codex_observed_file" >/dev/null; then
    echo 'NG: common field完全一致filterでCodexの同一session eventが保持されません' >&2
    cat "$codex_observed_file" >&2
    return 1
  fi

  run_overview_query "失敗率" ".*" "cli" "comparison-bench" ".*" ".*" ".*" "$failure_cli_file"
  if ! jq -e '
    any(.data.result[]; .metric.agent == "claude_code" and (.["value"][1] | tonumber) > 0)
    and any(.data.result[]; .metric.agent == "codex" and (.["value"][1] | tonumber) == 0)
  ' "$failure_cli_file" >/dev/null; then
    echo 'NG: 失敗率queryが非0 agentとtrue-only 0% agentを区別できません' >&2
    cat "$failure_cli_file" >&2
    return 1
  fi

  run_overview_query "失敗率" "codex" "desktop" "comparison-bench" ".*" ".*" ".*" "$failure_desktop_file"
  if ! jq -e '
    any(.data.result[]; .metric.agent == "codex" and (.["value"][1] | tonumber) > 0)
  ' "$failure_desktop_file" >/dev/null; then
    echo 'NG: success=falseを持つCodex desktopの失敗率が非0になりません' >&2
    cat "$failure_desktop_file" >&2
    return 1
  fi

  run_overview_query "失敗率" "codex" "ide" "comparison-bench" ".*" ".*" ".*" "$failure_ide_file"
  if ! jq -e '.data.result | length == 0' "$failure_ide_file" >/dev/null; then
    echo 'NG: success telemetry欠損agent/clientがN/Aになりません' >&2
    cat "$failure_ide_file" >&2
    return 1
  fi

  run_overview_query "セッション別 平均response時間分布" ".*" ".*" "comparison-bench" ".*" ".*" ".*" "$duration_file"
  if ! jq -e '
    any(.data.result[]; .metric.agent == "claude_code")
    and any(.data.result[]; .metric.agent == "codex")
  ' "$duration_file" >/dev/null; then
    echo 'NG: 両agentのduration dashboard queryが非空になりません' >&2
    cat "$duration_file" >&2
    return 1
  fi
}

behavior_loki_expression() {
  local dashboard_path=$1
  local title=$2
  local ref_id=$3
  local workspace=${4:-behavior-bench}
  local query

  query="$(jq -er --arg title "$title" --arg ref_id "$ref_id" '
    [
      .panels[]
      | select(.title == $title)
      | .targets[]
      | select(.refId == $ref_id)
      | .expr
    ]
    | if length == 1 then .[0] else error("target式が一意ではありません") end
  ' "$dashboard_path")" || {
    echo "NG: behavior target式を取得できません: $title/$ref_id" >&2
    return 1
  }

  query="${query//\$__range/5m}"
  query="${query//\$__interval/1m}"
  query="${query//\$agent/.*}"
  query="${query//\$client/.*}"
  query="${query//\$workspace/$workspace}"
  query="${query//\$model/.*}"
  query="${query//\$originator/.*}"
  query="${query//\$session_source/.*}"
  query="${query//\$approval_policy/.*}"
  query="${query//\$sandbox_policy/.*}"
  printf '%s' "$query"
}

run_behavior_loki_query() {
  local dashboard_path=$1
  local title=$2
  local ref_id=$3
  local result_file=$4
  local workspace=${5:-behavior-bench}
  local query

  query="$(behavior_loki_expression "$dashboard_path" "$title" "$ref_id" "$workspace")"
  if [[ "$query" == *llmd_scope* ]]; then
    query="${query//\$\{session:percentencode\}/}"
    query="${query//\$\{source:percentencode\}/.*}"
    "${test_compose[@]}" exec -T session-query-test python3 -c '
import sys
from urllib.parse import urlencode
from urllib.request import urlopen
with urlopen("http://127.0.0.1:8080/loki/api/v1/query?" + urlencode({"query":sys.argv[1]}), timeout=8) as response:
    print(response.read().decode())
' "$query" >"$result_file"
  elif ! curl -sS -G --data-urlencode "query=$query" \
    http://127.0.0.1:13100/loki/api/v1/query >"$result_file"; then
    echo "NG: behavior queryをLokiへ送信できません: $title/$ref_id" >&2
    return 1
  fi
  if ! jq -e '.status == "success"' "$result_file" >/dev/null; then
    echo "NG: behavior queryをLoki 3.3.2が実行できません: $title/$ref_id" >&2
    cat "$result_file" >&2
    printf '\nquery=%s\n' "$query" >&2
    return 1
  fi
}

assert_behavior_loki_no_series() {
  local assertion_name=$1
  local dashboard_path=$2
  local title=$3
  local ref_id=$4
  local workspace=$5
  local result_file="$tmp_dir/behavior-${assertion_name}.json"

  run_behavior_loki_query "$dashboard_path" "$title" "$ref_id" "$result_file" "$workspace"
  if ! jq -e '.data.result | length == 0' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: seriesが存在します" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_behavior_agent_value() {
  local assertion_name=$1
  local dashboard_path=$2
  local title=$3
  local ref_id=$4
  local agent=$5
  local expected=$6
  local result_file="$tmp_dir/behavior-${assertion_name}.json"

  run_behavior_loki_query "$dashboard_path" "$title" "$ref_id" "$result_file"
  if ! jq -e --arg agent "$agent" --argjson expected "$expected" '
    [
      .data.result[]
      | select(.metric.agent == $agent)
      | .value[1]
      | tonumber
    ] as $values
    | ($values | length == 1)
      and ($values[0] >= ($expected - 0.000001))
      and ($values[0] <= ($expected + 0.000001))
  ' "$result_file" >/dev/null; then
    echo "NG: $assertion_name: $agent expected $expected" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_behavior_loki_query_parser() {
  local query_file="$tmp_dir/behavior-loki-queries.tsv"
  local result_file="$tmp_dir/behavior-loki-parser.json"
  local dashboard_path
  local title
  local ref_id

  jq -r '
    .panels[]
    | select(.datasource.uid == "loki" or .datasource.uid == "loki-session")
    | .title as $title
    | .targets[]?
    | select(.expr | startswith("{llm_dashboard_view=") | not)
    | [$title, .refId]
    | @tsv
  ' "$investigation_dashboard_path" >"$query_file"
  jq -r '
    .panels[]
    | select(.datasource.uid == "loki")
    | .title as $title
    | .targets[]?
    | [$title, .refId]
    | @tsv
  ' "$autonomy_dashboard_path" >>"$query_file"

  while IFS=$'\t' read -r title ref_id; do
    if jq -e --arg title "$title" 'any(.panels[]; .title == $title)' \
      "$investigation_dashboard_path" >/dev/null; then
      dashboard_path="$investigation_dashboard_path"
    else
      dashboard_path="$autonomy_dashboard_path"
    fi
    run_behavior_loki_query "$dashboard_path" "$title" "$ref_id" "$result_file"
  done <"$query_file"

  echo 'behavior Loki query parser: OK'
}

assert_behavior_dashboard_runtime() {
  local first_edit_file="$tmp_dir/behavior-first-edit.json"

  python3 -IB tests/scoped-tool-actions.py --behavior-only
  python3 tests/session-query.py --legacy-reference

  run_behavior_loki_query "$investigation_dashboard_path" "最初の編集までの時間" A "$first_edit_file"
  if ! jq -e '
    [.data.result[] | {agent: .metric.agent, session: .metric.session_id, value: (.value[1] | tonumber)}] as $values
    | ($values | length == 2)
      and any($values[]; .agent == "claude_code" and .session == "claude-behavior-session" and .value == 20)
      and any($values[]; .agent == "codex" and .session == "codex-behavior-session" and .value == 20)
      and all($values[]; .session != "codex-behavior-no-start")
  ' "$first_edit_file" >/dev/null; then
    echo 'NG: first editのstart/write差またはstart欠損N/Aが一致しません' >&2
    jq -c '.data.result' "$first_edit_file" >&2
    return 1
  fi

  assert_behavior_agent_value approval-request-claude "$autonomy_dashboard_path" "Approval要求・承認・拒否" A claude_code 1
  assert_behavior_agent_value approval-request-codex "$autonomy_dashboard_path" "Approval要求・承認・拒否" A codex 1
  assert_behavior_agent_value approval-approved-claude "$autonomy_dashboard_path" "Approval要求・承認・拒否" B claude_code 1
  assert_behavior_agent_value approval-approved-codex "$autonomy_dashboard_path" "Approval要求・承認・拒否" B codex 1
  assert_behavior_agent_value api-failure-claude "$autonomy_dashboard_path" "API失敗率" A claude_code 50
  assert_behavior_agent_value api-failure-codex "$autonomy_dashboard_path" "API失敗率" B codex 50
  assert_behavior_agent_value retry-claude "$autonomy_dashboard_path" "再試行" A claude_code 2
  assert_behavior_agent_value retry-codex "$autonomy_dashboard_path" "再試行" B codex 1
  assert_behavior_agent_value compaction-claude "$autonomy_dashboard_path" "Context Compaction" A claude_code 1
  assert_behavior_agent_value skill-claude "$autonomy_dashboard_path" "Skill利用" A claude_code 1
  assert_behavior_agent_value subagent-claude "$autonomy_dashboard_path" "Subagent利用" A claude_code 1
  assert_behavior_loki_no_series redacted-search-pattern "$investigation_dashboard_path" \
    "検索pattern一覧" A behavior-redacted-only

  echo 'behavior dashboard runtime values: OK'
}

assert_behavior_promql_parser() {
  local rules_file="$tmp_dir/behavior-promql-rules.yml"

  jq -s '
    [
      .[]
      | .panels[]
      | select(.datasource.uid == "prometheus")
      | .targets[]?.expr
      | gsub("\\$__range"; "5m")
      | gsub("\\$agent"; ".*")
      | gsub("\\$client"; ".*")
    ] as $expressions
    | {
        groups: [{
          name: "behavior_dashboard_parser",
          rules: ($expressions | to_entries | map({record: ("behavior_parser_" + (.key | tostring)), expr: .value}))
        }]
      }
  ' "$investigation_dashboard_path" "$autonomy_dashboard_path" >"$rules_file"

  docker run --rm --entrypoint=/bin/promtool \
    -v "$tmp_dir:/test:ro" \
    "${PROMETHEUS_IMAGE:-prom/prometheus:v3.1.0}" \
    check rules /test/behavior-promql-rules.yml >/dev/null
  echo 'behavior PromQL parser: OK'
}

behavior_prometheus_expression() {
  local title=$1
  local ref_id=$2
  local query

  query="$(jq -er --arg title "$title" --arg ref_id "$ref_id" '
    [
      .panels[]
      | select(.title == $title)
      | .targets[]
      | select(.refId == $ref_id)
      | .expr
    ]
    | if length == 1 then .[0] else error("target式が一意ではありません") end
  ' "$autonomy_dashboard_path")" || {
    echo "NG: behavior Prometheus target式を取得できません: $title/$ref_id" >&2
    return 1
  }

  query="${query//\$__range/5m}"
  query="${query//\$agent/codex}"
  query="${query//\$client/.*}"
  printf '%s' "$query"
}

run_behavior_prometheus_query() {
  local title=$1
  local ref_id=$2
  local result_file=$3
  local query

  query="$(behavior_prometheus_expression "$title" "$ref_id")"
  if ! curl -fsS -G --data-urlencode "query=$query" \
    http://127.0.0.1:13090/api/v1/query >"$result_file"; then
    echo "NG: behavior Prometheus queryをAPIへ送信できません: $title/$ref_id" >&2
    return 1
  fi
  if ! jq -e '.status == "success"' "$result_file" >/dev/null; then
    echo "NG: behavior Prometheus queryをAPIが実行できません: $title/$ref_id" >&2
    cat "$result_file" >&2
    return 1
  fi
}

assert_behavior_prometheus_positive() {
  local title=$1
  local ref_id=$2
  local result_file="$tmp_dir/behavior-prometheus-positive-${ref_id}.json"

  run_behavior_prometheus_query "$title" "$ref_id" "$result_file"
  if ! jq -e '
    (.data.result | length == 1)
    and (.data.result[0].metric.agent == "codex")
    and ((.data.result[0].value[1] | tonumber) > 0)
  ' "$result_file" >/dev/null; then
    echo "NG: behavior native counterのincreaseが正になりません: $title/$ref_id" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_behavior_prometheus_approx() {
  local title=$1
  local ref_id=$2
  local expected=$3
  local result_file="$tmp_dir/behavior-prometheus-approx-${ref_id}.json"

  run_behavior_prometheus_query "$title" "$ref_id" "$result_file"
  if ! jq -e --argjson expected "$expected" '
    (.data.result | length == 1)
    and (.data.result[0].metric.agent == "codex")
    and ((.data.result[0].value[1] | tonumber) >= ($expected - 0.000001))
    and ((.data.result[0].value[1] | tonumber) <= ($expected + 0.000001))
  ' "$result_file" >/dev/null; then
    echo "NG: behavior native durationのseconds換算が一致しません: $title/$ref_id expected=$expected" >&2
    jq -c '.data.result' "$result_file" >&2
    return 1
  fi
}

assert_behavior_prometheus_runtime() {
  local config_file="$tmp_dir/behavior-prometheus.json"
  local increment_fixture="$tmp_dir/codex-metrics-increment.json"
  local ready_file="$tmp_dir/prometheus-ready.txt"
  local probe_file="$tmp_dir/behavior-prometheus-probe.json"
  local deadline
  local now_seconds

  assert_behavior_native_metric_names

  jq -n '{
    global: {scrape_interval: "1s", evaluation_interval: "1s"},
    scrape_configs: [{
      job_name: "otelcol-test",
      static_configs: [{targets: ["otelcol-test:8889"]}]
    }]
  }' >"$config_file"

  docker rm -f "$prometheus_test_container" >/dev/null 2>&1 || true
  docker run --rm -d \
    --name "$prometheus_test_container" \
    --network cc-telemetry-test_default \
    --network-alias prometheus \
    -p 127.0.0.1:13090:9090 \
    -v "$config_file:/etc/prometheus/prometheus.yml:ro" \
    "${PROMETHEUS_IMAGE:-prom/prometheus:v3.1.0}" \
    --config.file=/etc/prometheus/prometheus.yml \
    --storage.tsdb.path=/prometheus >/dev/null

  deadline=$((SECONDS + 60))
  while (( SECONDS < deadline )); do
    if curl -fsS http://127.0.0.1:13090/-/ready >"$ready_file" 2>/dev/null \
      && curl -fsS -G --data-urlencode 'query=codex_task_compact_total{agent="codex",client="desktop"}' \
        2>/dev/null \
        http://127.0.0.1:13090/api/v1/query >"$probe_file" \
      && jq -e '.status == "success" and (.data.result | length == 1)' \
        "$probe_file" >/dev/null; then
      break
    fi
    sleep 1
  done
  if ! jq -e '.status == "success" and (.data.result | length == 1)' \
    "$probe_file" >/dev/null 2>&1; then
    echo 'NG: 隔離PrometheusがCollectorのnative metricをscrapeできません' >&2
    curl -fsS http://127.0.0.1:13090/api/v1/targets \
      | jq -c '.data.activeTargets[]? | {health, lastError, scrapeUrl}' >&2 || true
    docker exec "$prometheus_test_container" \
      wget -q -O- http://otelcol-test:8889/metrics 2>/dev/null \
      | grep '^codex_task_compact_total' >&2 || true
    docker logs "$prometheus_test_container" >&2 || true
    return 1
  fi

  now_seconds="$(date +%s)"
  jq --arg now "${now_seconds}000000000" '
    .resourceMetrics |= map(select([.scopeMetrics[].metrics[].name] | index("agent.activity") | not))
    | (.resourceMetrics[].scopeMetrics[].metrics[] | select(.sum != null).sum.dataPoints[]) |= (
      .timeUnixNano = $now
      | if .asInt != null then .asInt = ((.asInt | tonumber) * 2 | floor | tostring) else . end
    )
    | (.resourceMetrics[].scopeMetrics[].metrics[] | select(.histogram != null).histogram.dataPoints[]) |= (
      .timeUnixNano = $now
      | .count = ((.count | tonumber) * 2 | floor | tostring)
      | .sum = (.sum * 2)
      | .bucketCounts = [.bucketCounts[] | (tonumber * 2 | floor | tostring)]
    )
  ' "$tmp_dir/codex-metrics.json" >"$increment_fixture"
  curl -fsS -H 'Content-Type: application/json' \
    --data-binary @"$increment_fixture" \
    http://127.0.0.1:14318/v1/metrics >/dev/null

  deadline=$((SECONDS + 30))
  while (( SECONDS < deadline )); do
    if curl -fsS -G \
      --data-urlencode 'query=codex_task_compact_total{agent="codex",client="desktop"}' \
      http://127.0.0.1:13090/api/v1/query >"$probe_file" 2>/dev/null \
      && jq -e '
        .status == "success"
        and (.data.result | length == 1)
        and ((.data.result[0].value[1] | tonumber) >= 2)
      ' "$probe_file" >/dev/null 2>&1; then
      break
    fi
    sleep 1
  done
  if ! jq -e '
    .status == "success"
    and (.data.result | length == 1)
    and ((.data.result[0].value[1] | tonumber) >= 2)
  ' "$probe_file" >/dev/null 2>&1; then
    echo 'NG: 隔離Prometheusが更新後のnative counterを観測できません' >&2
    jq -c '.' "$probe_file" >&2 || true
    return 1
  fi

  assert_behavior_prometheus_positive "Context Compaction — Codex native" A
  assert_behavior_prometheus_positive "Native feature coverage" A
  assert_behavior_prometheus_positive "Native feature coverage" B
  assert_behavior_prometheus_positive "Native feature coverage" C
  assert_behavior_prometheus_approx "TTFT / TTFM / Turn Duration" A 0.7
  assert_behavior_prometheus_approx "TTFT / TTFM / Turn Duration" B 0.9
  assert_behavior_prometheus_approx "TTFT / TTFM / Turn Duration" C 3

  docker rm -f "$prometheus_test_container" >/dev/null
  echo 'behavior Prometheus API runtime values: OK'
}

assert_behavior_grafana_provisioning() {
  local deadline=$((SECONDS + 60))
  local health_file="$tmp_dir/grafana-health.json"
  local dashboard_file="$tmp_dir/grafana-dashboard.json"
  local uid

  docker rm -f "$grafana_test_container" >/dev/null 2>&1 || true
  docker run --rm -d \
    --name "$grafana_test_container" \
    --network cc-telemetry-test_default \
    -p 127.0.0.1:13000:3000 \
    -e GF_SECURITY_ADMIN_USER=admin \
    -e GF_SECURITY_ADMIN_PASSWORD=behavior-test \
    -e GF_USERS_ALLOW_SIGN_UP=false \
    -v "$PWD/grafana/provisioning:/etc/grafana/provisioning:ro" \
    "${GRAFANA_TEST_IMAGE:-grafana/grafana:11.4.0}" >/dev/null

  while (( SECONDS < deadline )); do
    if curl -fsS http://127.0.0.1:13000/api/health >"$health_file" 2>/dev/null \
      && jq -e '.database == "ok"' "$health_file" >/dev/null; then
      break
    fi
    sleep 1
  done
  if ! jq -e '.database == "ok"' "$health_file" >/dev/null 2>&1; then
    echo 'NG: 隔離Grafanaが60秒以内にreadyになりません' >&2
    docker logs "$grafana_test_container" >&2 || true
    return 1
  fi

  for uid in \
    agent-comparison-investigation-editing \
    agent-comparison-autonomy-reliability \
    agent-comparison-session-comparison \
    agent-comparison-telemetry-health; do
    case "$uid" in
      agent-comparison-session-comparison)
        required_panel="Model responses"
        ;;
      agent-comparison-telemetry-health)
        required_panel="Component health"
        ;;
      *)
        required_panel=""
        ;;
    esac
    if ! curl -fsS -u admin:behavior-test \
      "http://127.0.0.1:13000/api/dashboards/uid/$uid" >"$dashboard_file" \
      || ! jq -e --arg uid "$uid" --arg required_panel "$required_panel" '
        .dashboard.uid == $uid
        and .meta.provisioned == true
        and (
          $required_panel == ""
          or any(.dashboard.panels[]; .title == $required_panel)
        )
      ' \
        "$dashboard_file" >/dev/null; then
      echo "NG: 隔離Grafana APIへprovision済みdashboardがありません: $uid" >&2
      cat "$dashboard_file" >&2 || true
      return 1
    fi
  done

  docker rm -f "$grafana_test_container" >/dev/null
  echo 'behavior Grafana provisioning API: OK'
}

assert_behavior_native_metric_names() {
  local metrics_file="$tmp_dir/behavior-native-metrics.txt"
  local metric_name
  local required_names=(
    codex_api_request_total
    codex_tool_call_total
    codex_approval_requested_total
    codex_mcp_call_total
    codex_task_compact_total
    codex_skill_injected_total
    codex_multi_agent_spawn_total
    codex_api_request_duration_ms_milliseconds_sum
    codex_api_request_duration_ms_milliseconds_count
    codex_tool_call_duration_ms_milliseconds_sum
    codex_tool_call_duration_ms_milliseconds_count
    codex_mcp_call_duration_ms_milliseconds_sum
    codex_mcp_call_duration_ms_milliseconds_count
    codex_turn_e2e_duration_ms_milliseconds_sum
    codex_turn_e2e_duration_ms_milliseconds_count
    codex_turn_ttft_duration_ms_milliseconds_sum
    codex_turn_ttft_duration_ms_milliseconds_count
    codex_turn_ttfm_duration_ms_milliseconds_sum
    codex_turn_ttfm_duration_ms_milliseconds_count
  )

  curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file"
  for metric_name in "${required_names[@]}"; do
    if ! grep -q "^${metric_name}[{ ]" "$metrics_file"; then
      echo "NG: pinned Collector 0.116.1のnative metric実名がありません: $metric_name" >&2
      return 1
    fi
  done
  echo 'behavior native metric names: OK'
}

assert_normalized_log_count() {
  local metrics_file="$tmp_dir/prometheus-metrics.txt"
  local deadline=$((SECONDS + 15))

  while (( SECONDS < deadline )); do
    if curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file" \
      && grep -Eq '^agent_telemetry_events_total\{agent="claude_code",client="cli",event_kind="token_usage"\} [0-9]+(\.[0-9]+)?$' "$metrics_file" \
      && grep -Eq '^agent_telemetry_events_total\{agent="codex",client="unknown",event_kind="token_usage"\} [0-9]+(\.[0-9]+)?$' "$metrics_file" \
      && grep -Eq '^agent_telemetry_events_total\{agent="claude_code",client="cli",event_kind="tool_activity"\} [0-9]+(\.[0-9]+)?$' "$metrics_file" \
      && grep -Eq '^agent_telemetry_events_total\{agent="codex",client="unknown",event_kind="tool_activity"\} [0-9]+(\.[0-9]+)?$' "$metrics_file"; then
      break
    fi
    sleep 1
  done

  if ! grep -Eq '^agent_telemetry_events_total\{agent="claude_code",client="cli",event_kind="token_usage"\} [0-9]+(\.[0-9]+)?$' "$metrics_file" \
    || ! grep -Eq '^agent_telemetry_events_total\{agent="codex",client="unknown",event_kind="token_usage"\} [0-9]+(\.[0-9]+)?$' "$metrics_file" \
    || ! grep -Eq '^agent_telemetry_events_total\{agent="claude_code",client="cli",event_kind="tool_activity"\} [0-9]+(\.[0-9]+)?$' "$metrics_file" \
    || ! grep -Eq '^agent_telemetry_events_total\{agent="codex",client="unknown",event_kind="tool_activity"\} [0-9]+(\.[0-9]+)?$' "$metrics_file"; then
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
    tool_category tool_native file_path target_paths command_category detection_source \
    claude-token-primary codex-token-primary api_request response.completed; do
    if grep '^agent_telemetry_events_total{' "$metrics_file" | grep -Fq "$forbidden"; then
      echo "NG: count metricへraw logまたは高cardinality値が到達しました: $forbidden" >&2
      return 1
    fi
  done
}

assert_native_metric_contract() {
  local metrics_file="$tmp_dir/native-prometheus-metrics.txt"
  local claude_line
  local codex_line
  local codex_lines
  local unknown_line
  local count_lines

  curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file"
  claude_line="$(grep '^claude_code_token_usage{' "$metrics_file" | head -n 1 || true)"
  codex_lines="$(grep '^codex_turn_token_usage_sum{' "$metrics_file" || true)"
  codex_line="$(printf '%s\n' "$codex_lines" | grep 'token_type="input"' | head -n 1 || true)"
  unknown_line="$(grep '^custom_metric{' "$metrics_file" | head -n 1 || true)"
  count_lines="$(grep '^agent_telemetry_events_total{' "$metrics_file" || true)"

  if [[ -z "$claude_line" || -z "$codex_line" || -z "$unknown_line" || -z "$count_lines" ]]; then
    echo 'NG: Claude/Codex/unknownのnative metric名または共通count metric名が維持されていません' >&2
    grep -E '^(claude|codex|custom|agent_telemetry)' "$metrics_file" >&2 || true
    "${test_compose[@]}" logs --no-color otelcol-test >&2 || true
    return 1
  fi

  if [[ "$claude_line" != *'agent="claude_code"'* \
    || "$claude_line" != *'client="cli"'* \
    || "$claude_line" != *'session_id="claude-native-session-compat"'* \
    || "$claude_line" != *'model="claude-opus-5[1m]"'* \
    || "$claude_line" != *'query_source="auxiliary"'* \
    || "$claude_line" != *'skill_name="risk-adaptive-engineering"'* \
    || "$claude_line" != *'agent_name="task-reviewer"'* \
    || "$claude_line" != *'decision="accept"'* \
    || "$claude_line" != *'type="input"'* ]]; then
    echo 'NG: Claude native metricのclosed allowlist labelが維持されません' >&2
    printf '%s\n' "$claude_line" >&2
    return 1
  fi

  if [[ "$codex_line" != *'agent="codex"'* \
    || "$codex_line" != *'client="desktop"'* \
    || "$codex_line" != *'token_type="input"'* ]]; then
    echo 'NG: Codex native metricのclosed allowlist labelが維持されません' >&2
    printf '%s\n' "$codex_line" >&2
    return 1
  fi

  if [[ "$unknown_line" == *'agent='* \
    || "$unknown_line" == *'client='* \
    || "$unknown_line" == *'session_id='* \
    || "$unknown_line" != *'type="input"'* ]]; then
    echo 'NG: unknown metricの名前/値またはclosed allowlist境界が一致しません' >&2
    printf '%s\n' "$unknown_line" >&2
    return 1
  fi

  if printf '%s\n%s\n' "$codex_lines" "$count_lines" \
    | grep -Eq '(^|[,{])(session_id|model|workspace|path|file_path|cwd|originator|session_source|safe_)'; then
    echo 'NG: Codex native metricまたは共通count metricへ高cardinality labelが追加されました' >&2
    printf '%s\n%s\n' "$codex_lines" "$count_lines" >&2
    return 1
  fi

  if printf '%s\n' "$claude_line" \
    | grep -Eq '(^|[,{])(workspace|path|file_path|cwd|originator|session_source|safe_)'; then
    echo 'NG: Claude native metricでclosed allowlist外labelが維持されました' >&2
    printf '%s\n' "$claude_line" >&2
    return 1
  fi

  if ! printf '%s\n%s\n%s\n' "$claude_line" "$codex_lines" "$unknown_line" | ruby -e '
    allowed = %w[agent client model type token_type tool command_category query_source skill_name agent_name decision session_id]
    invalid = STDIN.each_line.filter_map do |line|
      keys = line.scan(/(?:\{|,)([A-Za-z_][A-Za-z0-9_]*)="/).flatten
      extra = keys - allowed
      [line.strip, extra] unless extra.empty?
    end
    abort invalid.map { |line, extra| "#{extra.join(",")}: #{line}" }.join("\n") unless invalid.empty?
  '; then
    echo 'NG: native metricへclosed allowlist外labelがあります' >&2
    return 1
  fi

  local forbidden
  for forbidden in \
    RESOURCE_RAW_AGENT_SHOULD_NOT_SURVIVE \
    RESOURCE_RAW_CLIENT_SHOULD_NOT_SURVIVE \
    DATAPOINT_RAW_AGENT_SHOULD_NOT_SURVIVE \
    DATAPOINT_RAW_CLIENT_SHOULD_NOT_SURVIVE \
    UNKNOWN_RESOURCE_AGENT_SHOULD_NOT_SURVIVE \
    UNKNOWN_RESOURCE_CLIENT_SHOULD_NOT_SURVIVE \
    UNKNOWN_RESOURCE_SESSION_SHOULD_NOT_SURVIVE \
    UNKNOWN_DATAPOINT_AGENT_SHOULD_NOT_SURVIVE \
    UNKNOWN_DATAPOINT_CLIENT_SHOULD_NOT_SURVIVE \
    UNKNOWN_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE \
    RESOURCE_USER_EMAIL_SHOULD_NOT_SURVIVE \
    RESOURCE_HYPHEN_EMAIL_SHOULD_NOT_SURVIVE \
    RESOURCE_NESTED_EMAIL_SHOULD_NOT_SURVIVE \
    RESOURCE_TENANT_ORG_SHOULD_NOT_SURVIVE \
    RESOURCE_ACCOUNT_UUID_SHOULD_NOT_SURVIVE \
    RESOURCE_ACCOUNT_ID_SHOULD_NOT_SURVIVE \
    RESOURCE_ORGANIZATION_ID_SHOULD_NOT_SURVIVE \
    RESOURCE_PATH_SHOULD_NOT_SURVIVE \
    RESOURCE_VALUE_PATH_SHOULD_NOT_SURVIVE \
    RESOURCE_WINDOWS_PATH_SHOULD_NOT_SURVIVE \
    RESOURCE_UNC_PATH_SHOULD_NOT_SURVIVE \
    NESTED_PATH_SHOULD_NOT_SURVIVE \
    DATAPOINT_USER_ID_SHOULD_NOT_SURVIVE \
    DATAPOINT_ENDUSER_ID_SHOULD_NOT_SURVIVE \
    DATAPOINT_NESTED_EMAIL_SHOULD_NOT_SURVIVE \
    DATAPOINT_EMAIL_SHOULD_NOT_SURVIVE \
    DATAPOINT_ACCOUNT_UUID_SHOULD_NOT_SURVIVE \
    DATAPOINT_ACCOUNT_ID_SHOULD_NOT_SURVIVE \
    DATAPOINT_USER_NAME_SHOULD_NOT_SURVIVE \
    DATAPOINT_PATH_SHOULD_NOT_SURVIVE \
    DATAPOINT_VALUE_PATH_SHOULD_NOT_SURVIVE \
    DATAPOINT_WINDOWS_PATH_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_MODEL_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_EXACT_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_NESTED_DOT_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_NESTED_UNDERSCORE_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_UPPER_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_DATAPOINT_NESTED_DOT_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_DATAPOINT_NESTED_UNDERSCORE_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_DATAPOINT_UPPER_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_WORKSPACE_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_ORIGINATOR_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_SESSION_SOURCE_SHOULD_NOT_SURVIVE \
    CODEX_RESOURCE_SESSION_SHOULD_NOT_SURVIVE \
    CODEX_RESOURCE_MODEL_SHOULD_NOT_SURVIVE \
    CODEX_RESOURCE_WORKSPACE_SHOULD_NOT_SURVIVE \
    CODEX_RESOURCE_ORIGINATOR_SHOULD_NOT_SURVIVE \
    CODEX_RESOURCE_SESSION_SOURCE_SHOULD_NOT_SURVIVE \
    CODEX_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE \
    CODEX_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE \
    CODEX_DATAPOINT_WORKSPACE_SHOULD_NOT_SURVIVE \
    CODEX_DATAPOINT_ORIGINATOR_SHOULD_NOT_SURVIVE \
    CODEX_DATAPOINT_SESSION_SOURCE_SHOULD_NOT_SURVIVE \
    SPOOF_RESOURCE_SESSION_SHOULD_NOT_SURVIVE \
    SPOOF_RESOURCE_MODEL_SHOULD_NOT_SURVIVE \
    SPOOF_DATAPOINT_SESSION_SHOULD_NOT_SURVIVE \
    SPOOF_DATAPOINT_MODEL_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_RAW_PROMPT_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_RAW_TOOL_OUTPUT_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_RAW_TOOL_ARGS_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_RAW_TOOL_COMMAND_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_RAW_TOOL_PATCH_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_CREDENTIAL_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_PASSWORD_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_USER_SHOULD_NOT_SURVIVE \
    RESOURCE_METRIC_ACCOUNT_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_RAW_PROMPT_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_RAW_TOOL_OUTPUT_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_RAW_TOOL_ARGS_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_RAW_TOOL_COMMAND_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_RAW_TOOL_PATCH_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_CREDENTIAL_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_PASSWORD_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_USER_SHOULD_NOT_SURVIVE \
    DATAPOINT_METRIC_ACCOUNT_SHOULD_NOT_SURVIVE \
    MODEL_PATH_SHOULD_NOT_SURVIVE \
    QUERY_SOURCE_SECRET_SHOULD_NOT_SURVIVE \
    'raw prompt should not survive' \
    'git status should not survive' \
    sk-fixture123456789 \
    AKIA1234567890ABCDEF \
    ghp_12345678901234567890 \
    api-key=fixture123456 \
    password:fixture123456 \
    secret=fixture123456 \
    'Bearer fixture123456' \
    metric-fixture@example.com \
    /Users/metric-fixture/; do
    if grep -Fq "$forbidden" "$metrics_file"; then
      echo "NG: metricのresource/datapointから識別属性またはpathが除去されません: $forbidden" >&2
      grep -E '^(claude_code_token_usage|codex_turn_token_usage)' "$metrics_file" >&2 || true
      return 1
    fi
  done
}

assert_claude_exact_session_boundary() {
  local metrics_file="$tmp_dir/claude-session-metrics.txt"
  local claude_line

  curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file"
  claude_line="$(grep '^claude_code_token_usage{' "$metrics_file" | head -n 1 || true)"

  if [[ -z "$claude_line" \
    || "$claude_line" != *'session_id="claude-native-session-compat"'* \
    || "$(printf '%s\n' "$claude_line" | grep -o 'session_id="' | wc -l | tr -d ' ')" != "1" \
    || "$claude_line" == *'auth_session_id='* \
    || "$claude_line" == *'nested_session_id='* \
    || "$claude_line" == *'SESSION_ID='* ]]; then
    echo 'NG: Claude metricでexact lowercase datapoint session_id以外が維持されました' >&2
    grep '^claude_code_token_usage' "$metrics_file" >&2 || true
    return 1
  fi

  local forbidden
  for forbidden in \
    CLAUDE_RESOURCE_EXACT_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_NESTED_DOT_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_NESTED_UNDERSCORE_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_RESOURCE_UPPER_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_DATAPOINT_NESTED_DOT_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_DATAPOINT_NESTED_UNDERSCORE_SESSION_SHOULD_NOT_SURVIVE \
    CLAUDE_DATAPOINT_UPPER_SESSION_SHOULD_NOT_SURVIVE; do
    if grep -Fq "$forbidden" "$metrics_file"; then
      echo "NG: Claude metricへsession同義keyの値が残りました: $forbidden" >&2
      return 1
    fi
  done
}

assert_codex_multi_datapoint_classification() {
  local metrics_file="$tmp_dir/codex-multi-datapoint-metrics.txt"
  local codex_lines
  local input_line
  local output_line

  curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file"
  codex_lines="$(grep '^codex_turn_token_usage_sum{' "$metrics_file" || true)"
  input_line="$(printf '%s\n' "$codex_lines" | grep 'token_type="input"' | head -n 1 || true)"
  output_line="$(printf '%s\n' "$codex_lines" | grep 'token_type="output"' | head -n 1 || true)"

  if [[ "$(printf '%s\n' "$codex_lines" | grep -c '^codex_turn_token_usage_sum{' || true)" -lt 6 \
    || "$input_line" != *'agent="codex"'* \
    || "$input_line" != *'client="desktop"'* \
    || "$output_line" != *'agent="codex"'* \
    || "$output_line" != *'client="desktop"'* \
    || "$input_line" != *'token_type="input"'* \
    || "$output_line" != *'token_type="output"'* ]]; then
    echo 'NG: 同一Codex resourceの2 datapointがともdesktopへ分類されません' >&2
    printf '%s\n' "$codex_lines" >&2
    return 1
  fi
}

assert_native_count_spoof_boundary() {
  local metrics_file="$tmp_dir/native-count-spoof-metrics.txt"
  local collector_logs
  local positive_line

  curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file"
  collector_logs="$("${test_compose[@]}" logs --no-color otelcol-test 2>&1 || true)"
  positive_line="$(grep '^agent_activity_events_total ' "$metrics_file" | head -n 1 || true)"

  if grep -q '^agent_telemetry_events{' "$metrics_file" \
    || grep -Fq 'spoof_marker="native-spoof' "$metrics_file" \
    || grep -Eq 'SPOOF_(RESOURCE|DATAPOINT)_(SESSION|MODEL)_SHOULD_NOT_SURVIVE' "$metrics_file"; then
    echo 'NG: 外部reserved count metricがPrometheus seriesまたはraw属性を生成しました' >&2
    grep -E '^agent_telemetry_events(_total)?' "$metrics_file" >&2 || true
    return 1
  fi

  if [[ "$positive_line" != 'agent_activity_events_total 31' ]]; then
    echo 'NG: reserved namespace外native metricの名前/値またはclosed属性境界が一致しません' >&2
    printf '%s\n' "$positive_line" >&2
    return 1
  fi

  if ! grep -Eq '^agent_telemetry_events_total\{agent="(claude_code|codex)",client="(cli|desktop|ide|unknown)",event_kind="(session_start|token_usage|tool_activity|approval|error)"\} [0-9]+(\.[0-9]+)?$' "$metrics_file"; then
    echo 'NG: reserved name drop後に正規count connector seriesが存在しません' >&2
    return 1
  fi

  if printf '%s\n' "$collector_logs" \
    | grep -Eiq 'failed to convert metric agent|duplicate label names.*agent_telemetry_events|agent_telemetry_events_total.*same name'; then
    echo 'NG: 外部reserved count metricがPrometheus family descriptor競合を発生させました' >&2
    printf '%s\n' "$collector_logs" \
      | grep -Ei 'failed to convert metric agent|duplicate label names.*agent_telemetry_events|agent_telemetry_events_total.*same name' >&2 \
      || true
    return 1
  fi
}

assert_collector_self_metrics() {
  local metrics_file="$tmp_dir/collector-self-metrics.txt"

  if ! curl -fsS http://127.0.0.1:18888/metrics >"$metrics_file"; then
    echo 'NG: Collector内部メトリクスendpoint :18888 が応答しません' >&2
    return 1
  fi

  if ! grep -q '^otelcol_' "$metrics_file"; then
    echo 'NG: Collector内部メトリクスendpointにotelcol metricがありません' >&2
    return 1
  fi
}

queue_size_value() {
  curl -fsS http://127.0.0.1:18888/metrics 2>/dev/null \
    | awk '
        /^otelcol_exporter_queue_size\{/ && /exporter="otlphttp\/loki"/ {
          print $NF
          found = 1
          exit
        }
        END { if (!found) exit 1 }
      '
}

wait_for_queue_state() {
  local expected=$1
  local deadline=$((SECONDS + 60))
  local value

  while (( SECONDS < deadline )); do
    value="$(queue_size_value || true)"
    if [[ "$expected" == "positive" && -n "$value" ]] \
      && awk -v value="$value" 'BEGIN { exit(value > 0 ? 0 : 1) }'; then
      return 0
    fi
    if [[ "$expected" == "zero" && -n "$value" ]] \
      && awk -v value="$value" 'BEGIN { exit(value == 0 ? 0 : 1) }'; then
      return 0
    fi
    sleep 1
  done

  return 1
}

enqueue_until_queue_positive() {
  local fixture_file=$1
  local deadline=$((SECONDS + 60))
  local flush_deadline
  local value

  while (( SECONDS < deadline )); do
    if ! curl -fsS -H 'Content-Type: application/json' \
      --data-binary @"$fixture_file" \
      http://127.0.0.1:14318/v1/logs >/dev/null; then
      return 1
    fi

    flush_deadline=$((SECONDS + 7))
    if (( flush_deadline > deadline )); then
      flush_deadline=$deadline
    fi
    while (( SECONDS < flush_deadline )); do
      value="$(queue_size_value || true)"
      if [[ -n "$value" ]] \
        && awk -v value="$value" 'BEGIN { exit(value > 0 ? 0 : 1) }'; then
        return 0
      fi
      sleep 1
    done
  done

  return 1
}

wait_for_loki_ready() {
  local deadline=$((SECONDS + 60))

  while (( SECONDS < deadline )); do
    if curl -fsS http://127.0.0.1:13100/ready >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done

  return 1
}

wait_for_loki_session() {
  local session_id=$1
  local result_file=$2
  local deadline=$((SECONDS + 60))

  while (( SECONDS < deadline )); do
    if curl -fsS -G \
      --data-urlencode "query={schema_version=\"1\"} |= \"$session_id\"" \
      --data-urlencode "start=$query_start" \
      --data-urlencode 'direction=forward' \
      --data-urlencode 'limit=100' \
      http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file" \
      && jq -e --arg session_id "$session_id" '
        any(.data.result[].values[]?[1]; fromjson | .session_id == $session_id)
      ' "$result_file" >/dev/null; then
      return 0
    fi
    sleep 1
  done

  return 1
}

assert_collector_runtime_and_storage_scope() {
  local collector_id
  local collector_user

  collector_id="$("${test_compose[@]}" ps -q otelcol-test)"
  collector_user="$(docker inspect --format '{{.Config.User}}' "$collector_id")"
  if [[ ! "$collector_user" =~ ^10001(:10001)?$ ]]; then
    echo "NG: Collector runtime userがUID 10001ではありません: $collector_user" >&2
    return 1
  fi

  if ! "${test_compose[@]}" run --rm --no-deps --entrypoint sh \
    otelcol-storage-init -ec '
      test "$(cat /var/lib/otelcol/storage-scope-sentinel)" = "storage-scope-sentinel"
      test "$(stat -c %u:%g /var/lib/otelcol/storage-scope-sentinel)" = "12345:12345"
      test "$(stat -c %u:%g /var/lib/otelcol/storage)" = "10001:10001"
    ' >/dev/null; then
    echo 'NG: initがstorage外sentinelを変更したか、storage所有者が10001:10001ではありません' >&2
    return 1
  fi
}

assert_queue_recovery() {
  local collector_id
  local session_id="queue-recovery-$(date +%s)-$$"
  local fixture_file="$tmp_dir/queue-recovery.json"
  local result_file="$tmp_dir/queue-recovery-result.json"
  local storage_dir="$tmp_dir/queue-storage"

  collector_id="$("${test_compose[@]}" ps -q otelcol-test)"

  if ! wait_for_queue_state zero; then
    echo 'NG: Loki exporterのqueue size実metricが存在しないか、初期値が0ではありません' >&2
    curl -fsS http://127.0.0.1:18888/metrics \
      | grep -E 'queue|retry|send_failed' >&2 || true
    return 1
  fi

  make_queue_recovery_fixture "$tmp_dir/codex-logs-base.json" "$fixture_file" "$session_id"
  "${test_compose[@]}" stop loki-test >/dev/null

  if ! enqueue_until_queue_positive "$fixture_file"; then
    "${test_compose[@]}" start loki-test >/dev/null 2>&1 || true
    echo 'NG: Loki停止中にexporter queue sizeが60秒以内に増加しません' >&2
    curl -fsS http://127.0.0.1:18888/metrics \
      | grep -E 'queue|retry|send_failed' >&2 || true
    return 1
  fi

  mkdir -p "$storage_dir"
  if ! "${test_compose[@]}" cp otelcol-test:/var/lib/otelcol/storage/. "$storage_dir" >/dev/null; then
    "${test_compose[@]}" start loki-test >/dev/null 2>&1 || true
    echo 'NG: test用永続queue storageを検査できません' >&2
    return 1
  fi

  local forbidden
  for forbidden in \
    QUEUE_RAW_BODY_SHOULD_NOT_REACH_DISK \
    QUEUE_RAW_PROMPT_SHOULD_NOT_REACH_DISK \
    QUEUE_RAW_COMMAND_SHOULD_NOT_REACH_DISK \
    QUEUE_RAW_PATCH_SHOULD_NOT_REACH_DISK \
    QUEUE_RAW_ARGS_SHOULD_NOT_REACH_DISK \
    QUEUE_RAW_OUTPUT_SHOULD_NOT_REACH_DISK \
    QUEUE_RAW_ABSOLUTE_PATH_SHOULD_NOT_REACH_DISK \
    QUEUE_RAW_PROMPT_EVENT_SHOULD_NOT_REACH_DISK; do
    if grep -aRFq "$forbidden" "$storage_dir"; then
      "${test_compose[@]}" start loki-test >/dev/null 2>&1 || true
      echo "NG: raw log値が永続queueへ到達しました: $forbidden" >&2
      return 1
    fi
  done

  if ! find "$storage_dir" -type f -size +0c -print -quit | grep -q .; then
    "${test_compose[@]}" start loki-test >/dev/null 2>&1 || true
    echo 'NG: queue sizeが正でも永続storageに非空fileがありません' >&2
    return 1
  fi

  "${test_compose[@]}" stop otelcol-test >/dev/null
  if ! "${test_compose[@]}" run --rm --no-deps --entrypoint sh \
    otelcol-storage-init -ec 'find /var/lib/otelcol/storage -type f -size +0c -print -quit | grep -q .' \
    >/dev/null; then
    "${test_compose[@]}" start loki-test >/dev/null 2>&1 || true
    echo 'NG: Collector停止後に永続queue fileが保持されません' >&2
    return 1
  fi

  docker start "$collector_id" >/dev/null
  if ! wait_for_otlp_endpoint; then
    "${test_compose[@]}" start loki-test >/dev/null 2>&1 || true
    echo 'NG: Loki停止中のCollector再起動が30秒以内に完了しません' >&2
    return 1
  fi
  if [[ -n "$("${test_compose[@]}" ps --status running -q loki-test)" ]]; then
    echo 'NG: Collector単独再起動前にLokiが復旧しました' >&2
    return 1
  fi
  "${test_compose[@]}" start loki-test >/dev/null
  if ! wait_for_loki_ready; then
    echo 'NG: Lokiが60秒以内にreadyへ復旧しません' >&2
    return 1
  fi

  if ! wait_for_loki_session "$session_id" "$result_file"; then
    echo 'NG: 永続queueのfixtureがLokiへ60秒以内に到達しません' >&2
    return 1
  fi

  if ! jq -e --arg session_id "$session_id" '
    [
      .data.result[].values[]?[1]
      | fromjson
      | select(.session_id == $session_id)
    ] as $lines
    | ($lines | length >= 1)
      and all($lines[];
        tostring
        | contains("QUEUE_RAW_")
        | not
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: 復旧fixtureがLokiへ到達しないか、raw値がLokiへ残りました' >&2
    return 1
  fi

  if ! wait_for_queue_state zero; then
    echo 'NG: Loki復旧後もexporter queue sizeが60秒以内に0へ戻りません' >&2
    curl -fsS http://127.0.0.1:18888/metrics \
      | grep -E 'queue|retry|send_failed' >&2 || true
    return 1
  fi
}

wait_for_fixture_session() {
  local session_id=$1
  local expected=$2
  local deadline=$((SECONDS + 40))
  local count

  while (( SECONDS < deadline )); do
    count="$(curl -fsS -G \
      --data-urlencode 'query={schema_version="1"}' \
      --data-urlencode "start=$query_start" \
      --data-urlencode 'limit=5000' \
      http://127.0.0.1:13100/loki/api/v1/query_range \
      | jq --arg s "$session_id" '[.data.result[].values[][1] | fromjson | select(.session_id == $s)] | length' 2>/dev/null || echo 0)"
    if [[ -n "$count" ]] && (( count >= expected )); then
      return 0
    fi
    sleep 1
  done

  printf 'NG: fixture session %s のevent が %s 件に達しません（現在 %s 件）\n' \
    "$session_id" "$expected" "${count:-0}" >&2
  return 1
}

# --- Codex v0.149.0 スキーマ回帰 -------------------------------------------
codex_v0149_logs() {
  local result_file="$tmp_dir/codex-v0149-loki.json"

  curl -fsS -G \
    --data-urlencode 'query={agent="codex"}' \
    --data-urlencode "start=$query_start" \
    --data-urlencode 'direction=forward' \
    --data-urlencode 'limit=1000' \
    http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file"
  printf '%s' "$result_file"
}

assert_codex_v0149_log_contract() {
  local result_file
  result_file="$(codex_v0149_logs)"

  # 1. event.kind を合成した source_event と token 正規化。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399")] as $lines
    | any($lines[];
        .source_event == "codex.sse_event:response.completed"
        and .usage_scope == "model_response"
        and .input_tokens == 1000
        and .output_tokens == 200
        and .cached_input_tokens == 700
        and .cache_write_input_tokens == 100
        and .reasoning_output_tokens == 50
        and .reported_total_tokens == 1200
        and .logical_input_tokens == 1000
        and .uncached_input_tokens == 300
        and .derived_total_tokens == 1200
        and .normalization_status == "complete"
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: v0.149.0のresponse.completedがtoken_usageへ正規化されません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.source_event | startswith("codex.sse_event")) | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 2. event_kind label が token_usage になり、event_timestamp が observed_time から入ること。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399" or .session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4") | . + {_kind: $r.stream.event_kind}] as $lines
    | any($lines[];
        .source_event == "codex.sse_event:response.completed"
        and ._kind == "token_usage"
        and (.event_timestamp | type) == "number"
        and .event_timestamp > 0
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: token_usage labelまたはobserved_time由来のevent_timestampが欠落しています' >&2
    return 1
  fi

  # 3. conversation.id が session_id へ入り、client が cli になること。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399" or .session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4") | . + {_client: $r.stream.client}] as $lines
    | ([$lines[] | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399")] | length) >= 10
    and ([$lines[] | select(.session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4")] | length) == 1
    and all($lines[]; ._client == "cli")
  ' "$result_file" >/dev/null; then
    echo 'NG: conversation.idのsession_id正規化またはcodex-tui originatorのclient判定が失敗しています' >&2
    jq -r '[.data.result[] | {client: .stream.client, n: (.values | length)}] | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 4. exec_command の arguments から search 分類と workspace 相対 path を取り出すこと。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399" or .session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4") | . + {_kind: $r.stream.event_kind, _cat: $r.stream.tool_category}] as $lines
    | any($lines[];
        .tool_native == "exec_command"
        and .command_category == "search"
        and ._cat == "search"
        and .operation == "search"
        and .file_path == "otelcol"
        and .path_scope == "workspace"
        and .workspace == "codex-v0149-workspace"
        and .workspace_basis == "cwd"
        and .reference_confidence == "heuristic"
      )
    and ([$lines[] | select(.tool_native == "exec_command" and .command_category == "git" and ._cat == "vcs")] | length) == 2
    and any($lines[];
        .tool_native == "exec_command"
        and .command_category == "read"
        and ._cat == "file"
        and .operation == "read"
        and .file_path == "docs/design.md"
        and .path_scope == "workspace"
      )
    and any($lines[];
        .tool_native == "exec_command"
        and .command_category == "read"
        and .file_path == ".agents/skills/executing-tasks/SKILL.md"
      )
    and any($lines[];
        .tool_native == "exec_command"
        and .command_category == "search"
        and .file_path == "otelcol/config.yaml"
      )
    and any($lines[];
        .tool_native == "exec_command"
        and .command_category == "search"
        and (.file_path // null) == null
        and .normalization_status == "partial"
      )
    and any($lines[];
        .tool_native == "exec_command"
        and .command_category == "read"
        and (.file_path // null) == null
        and .normalization_status == "partial"
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: exec_commandのargumentsからcommand_category/pathを正規化できていません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.tool_native == "exec_command") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 4b. tool_decision は tool_result ではないので approval のまま扱うこと。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399") | . + {_kind: $r.stream.event_kind, _cat: $r.stream.tool_category}] as $lines
    | any($lines[];
        .source_event == "codex.tool_decision"
        and ._kind == "approval"
        and .approval_decision == "approved"
        and (._cat // null) == null
        and (.tool_native // null) == null
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: codex.tool_decisionがapproval以外へ分類されています' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.source_event == "codex.tool_decision") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 4c. code mode（tool_name=exec）は内側の exec_command と二重計上しない。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399") | . + {_kind: $r.stream.event_kind, _cat: $r.stream.tool_category}] as $lines
    | any($lines[];
        .tool_native == "exec"
        and ._cat == "code_mode"
        and ._kind == "tool_activity"
        and .operation == "execute"
        and .detection_source == "code_mode"
        and (.file_path // null) == null
        and (.command_category // null) == null
      )
    and any($lines[];
        .source_event == "codex.sandbox_outcome"
        and (._kind // null) == null
        and (.tool_native // null) == null
        and .unknown_event != true
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: code mode / sandbox_outcome の分類が想定と異なります' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.tool_native == "exec" or .source_event == "codex.sandbox_outcome") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 5. apply_patch / multi-agent / MCP の分類。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399" or .session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4") | . + {_kind: $r.stream.event_kind, _cat: $r.stream.tool_category}] as $lines
    | any($lines[];
        .tool_native == "apply_patch"
        and ._cat == "edit"
        and (.target_paths // []) == ["otelcol/normalization.yaml"]
      )
    and any($lines[];
        .tool_native == "apply_patch"
        and (.target_paths // []) == ["docs/freeform-note.md"]
        and .tool_args_shape == "plain"
        and .normalization_status == "complete"
      )
    and any($lines[];
        .tool_native == "apply_patch"
        and (.target_paths // []) == ["docs/big-note.md"]
      )
    and any($lines[]; .tool_native == "exec_command" and .tool_args_shape == "json")
    and any($lines[]; .tool_native == "subagent" and .tool_args_shape == "json")
    and any($lines[];
        .tool_native == "update_plan"
        and ._cat == "other"
        and ._kind == "tool_activity"
        and .operation == "execute"
        and .normalization_status == "complete"
      )
    and any($lines[];
        ._cat == "other"
        and (.tool_native // null) == null
        and .normalization_status == "partial"
      )
    and any($lines[]; .tool_native == "subagent" and ._cat == "subagent")
    and any($lines[]; .tool_native == "mcp" and ._cat == "mcp" and .detection_source == "mcp")
  ' "$result_file" >/dev/null; then
    echo 'NG: apply_patch/multi-agent/MCPのtool分類がv0.149.0で機能していません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.tool_native != null) | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 6. 新規eventをunknown_eventにしないこと。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399" or .session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4")] as $lines
    | ($lines | length) == 27
    and all($lines[]; .unknown_event != true)
    and ([$lines[] | select(.source_event == "codex.websocket_request")] | length) >= 1
    and ([$lines[] | select(.source_event == "codex.startup_phase")] | length) >= 1
    and ([$lines[] | select(.source_event == "codex.agent_communication")] | length) >= 1
    and ([$lines[] | select(.source_event == "codex.turn_ttft")] | length) >= 1
    and ([$lines[] | select(.source_event == "codex.websocket_connect")] | length) >= 1
  ' "$result_file" >/dev/null; then
    echo 'NG: v0.149.0の新規eventがunknown_eventのままです' >&2
    jq -r '[.data.result[].values[][1] | fromjson | select(.unknown_event == true) | .source_event] | unique | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 7. 文字列で届く duration_ms / success を数値・真偽値へ寄せること。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399" or .session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4") | . + {_success: $r.stream.success}] as $lines
    | any($lines[]; .source_event == "codex.api_request" and .success == false and .duration_ms == 2100 and .attempt == 2 and .normalization_status == "complete" and ._success == "false")

    and any($lines[]; .tool_native == "exec_command" and .success == true and .duration_ms == 42)
  ' "$result_file" >/dev/null; then
    echo 'NG: 文字列型のduration_ms/successが正規化されていません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.source_event == "codex.api_request") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 7b. session を持たない /models event（attempt=0）も complete にすること。
  if ! jq -e '
    [.data.result[] as $r | $r.values[]?[1] | fromjson] as $lines
    | any($lines[];
        .source_event == "codex.api_request"
        and .duration_ms == 349
        and .attempt == 0
        and .success == true
        and .normalization_status == "complete"
        and (.session_id // null) == null
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: sessionを持たないcodex.api_request（attempt=0）がcompleteになりません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.source_event == "codex.api_request") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 8. event_id が record ごとに一意であること（timestamp=0 による衝突の回帰）。
  if ! jq -e '
    [.data.result[].values[][1] | fromjson | select(.session_id == "01a02cb7-20b2-71a2-b5d1-49fc04a49399" or .session_id == "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4") | .event_id] as $ids
    | ($ids | length) == 27 and ($ids | length) == ($ids | unique | length)
  ' "$result_file" >/dev/null; then
    echo 'NG: event_idが重複しています（event_timestamp=0の回帰）' >&2
    return 1
  fi

  # 9. 秘匿値・生の内容がLokiへ出ないこと。
  local forbidden
  for forbidden in \
    OUTPUT_SHOULD_NOT_SURVIVE \
    sk-fixture-secret-should-not-survive \
    acct-should-not-survive \
    fixture-user@example.invalid \
    ghostty \
    'rg -n normalization' \
    'git status' \
    '/tmp/codex-v0149-workspace'
  do
    if grep -qF -- "$forbidden" "$result_file"; then
      echo "NG: 禁止値がLokiへ到達しました: $forbidden" >&2
      return 1
    fi
  done
}

assert_codex_v0149_metric_contract() {
  local metrics_file="$tmp_dir/codex-v0149-metrics.txt"
  local token_lines
  local tool_lines

  curl -fsS http://127.0.0.1:18889/metrics >"$metrics_file"
  token_lines="$(grep '^codex_turn_token_usage_sum{' "$metrics_file" || true)"
  tool_lines="$(grep '^codex_tool_call_total{' "$metrics_file" || true)"

  if [[ -z "$token_lines" ]]; then
    echo 'NG: Histogram形式のcodex.turn.token_usageがPrometheusへ出ていません' >&2
    grep -E '^codex_turn_token_usage' "$metrics_file" >&2 || true
    "${test_compose[@]}" logs --no-color otelcol-test 2>&1 | grep -i 'misaligned\|histogram' >&2 || true
    return 1
  fi

  local token_type
  for token_type in total input cached_input cache_write_input output reasoning_output; do
    if ! printf '%s\n' "$token_lines" | grep -q "token_type=\"$token_type\""; then
      echo "NG: token_type=$token_type の内訳が失われています" >&2
      printf '%s\n' "$token_lines" >&2
      return 1
    fi
  done

  if printf '%s\n' "$token_lines" | grep -q 'token_type="sk-should-not-survive"'; then
    echo 'NG: allowlist外のtoken_typeが残りました' >&2
    return 1
  fi

  if [[ -z "$tool_lines" ]] \
    || ! printf '%s\n' "$tool_lines" | grep -q 'tool="exec_command"' \
    || ! printf '%s\n' "$tool_lines" | grep -q 'command_category="search"' \
    || ! printf '%s\n' "$tool_lines" | grep -q 'command_category="read"' \
    || ! printf '%s\n' "$tool_lines" | grep -q 'tool="apply_patch"'; then
    echo 'NG: codex.tool.callのtool/command_category labelが維持されていません' >&2
    printf '%s\n' "$tool_lines" >&2
    return 1
  fi

  if printf '%s\n' "$tool_lines" | grep -Eq 'tool="sk-|command_category="password'; then
    echo 'NG: allowlist外のtool/command_category値が残りました' >&2
    printf '%s\n' "$tool_lines" >&2
    return 1
  fi

  if ! printf '%s\n%s\n' "$token_lines" "$tool_lines" | ruby -e '
    allowed = %w[agent client model type query_source skill_name agent_name decision session_id token_type tool command_category]
    invalid = STDIN.each_line.filter_map do |line|
      next if line.strip.empty?
      keys = line.scan(/(?:\{|,)([A-Za-z_][A-Za-z0-9_]*)="/).flatten
      extra = keys - allowed
      [line.strip, extra] unless extra.empty?
    end
    abort invalid.map { |line, extra| "#{extra.join(",")}: #{line}" }.join("\n") unless invalid.empty?
  '; then
    echo 'NG: v0.149.0 native metricへclosed allowlist外labelがあります' >&2
    return 1
  fi
}

run_codex_v0149_test() {
  query_start="$(( $(date +%s) - 120 ))000000000"
  render_fixture tests/fixtures/codex-v0149-logs.json "$tmp_dir/codex-v0149-logs.json"
  render_fixture tests/fixtures/codex-v0149-metrics.json "$tmp_dir/codex-v0149-metrics.json"

  curl -fsS -H 'Content-Type: application/json' \
    --data-binary @"$tmp_dir/codex-v0149-logs.json" \
    http://127.0.0.1:14318/v1/logs
  curl -fsS -H 'Content-Type: application/json' \
    --data-binary @"$tmp_dir/codex-v0149-metrics.json" \
    http://127.0.0.1:14318/v1/metrics

  wait_for_ingestion
  wait_for_fixture_session "01a02cb7-20b2-71a2-b5d1-49fc04a49399" 26 || return 1
  wait_for_fixture_session "01a02cf9-6fa3-7cd0-9878-5ede9aa348a4" 1 || return 1

  if [[ -n "${TELEMETRY_DUMP:-}" ]]; then
    jq -r '.data.result[] as $r | $r.values[][1] | fromjson | ($r.stream | tostring) + "  " + tostring' "$(codex_v0149_logs)"
    grep -E '^codex_(turn_token_usage_sum|tool_call_total)\{' "$tmp_dir/codex-v0149-metrics.txt" 2>/dev/null || curl -fsS http://127.0.0.1:18889/metrics | grep -E '^codex_(turn_token_usage_sum|tool_call_total)\{'
  fi

  local failures=0
  assert_codex_v0149_log_contract || failures=1
  assert_codex_v0149_metric_contract || failures=1
  return "$failures"
}

# --- Claude Code 2.1.x スキーマ回帰 -----------------------------------------
assert_claude_current_log_contract() {
  local result_file="$tmp_dir/claude-current-loki.json"
  local session_id="c0dea1e5-2b31-4a77-9f10-8fd0a1b2c3d4"

  curl -fsS -G \
    --data-urlencode 'query={agent="claude_code"}' \
    --data-urlencode "start=$query_start" \
    --data-urlencode 'direction=forward' \
    --data-urlencode 'limit=1000' \
    http://127.0.0.1:13100/loki/api/v1/query_range >"$result_file"

  # 1. tool_input から file_path を取り出し、root不明の絶対pathは末尾2セグメントへ落とす。
  if ! jq -e --arg s "$session_id" '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == $s) | . + {_cat: $r.stream.tool_category}] as $lines
    | any($lines[];
        .tool_native == "Read"
        and .file_path == "app/main.ts"
        and .path_scope == "relative_tail"
        and .operation == "read"
        and ._cat == "file"
        and .duration_ms == 1693
        and .success == true
        and .normalization_status == "complete"
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: Claude CodeのReadでtool_input由来のfile_pathが正規化されません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.tool_native == "Read") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 2. Grep の pattern と path。
  if ! jq -e --arg s "$session_id" '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == $s) | . + {_cat: $r.stream.tool_category}] as $lines
    | any($lines[];
        .tool_native == "Grep"
        and .search_pattern == "normalization"
        and .file_path == "cappa/src"
        and .path_scope == "relative_tail"
        and ._cat == "search"
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: Claude CodeのGrepでsearch_pattern/pathが正規化されません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.tool_native == "Grep") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 3. Edit の target_paths。old_string / new_string は取り込まない。
  if ! jq -e --arg s "$session_id" '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == $s) | . + {_cat: $r.stream.tool_category}] as $lines
    | any($lines[]; .tool_native == "Edit" and ._cat == "edit" and (.target_paths // []) == ["app/main.ts"])
  ' "$result_file" >/dev/null; then
    echo 'NG: Claude CodeのEditでtarget_pathsが正規化されません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.tool_native == "Edit") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 4. Bash の command_category と検索path。
  if ! jq -e --arg s "$session_id" '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == $s) | . + {_cat: $r.stream.tool_category}] as $lines
    | any($lines[];
        .tool_native == "Bash"
        and .command_category == "search"
        and ._cat == "search"
        and .file_path == "otelcol"
        and .reference_confidence == "heuristic"
      )
    and any($lines[]; .tool_native == "Bash" and .command_category == "git" and ._cat == "vcs" and .success == false)
    and ([$lines[] | select(.tool_native == "Bash" and .command_category == "search")] | length) == 3
    and any($lines[];
        .tool_native == "Bash"
        and .command_category == "list_files"
        and ._cat == "file"
        and .operation == "read"
        and .file_path == "grafana/provisioning"
        and .tool_args_shape == "json"
      )
    and any($lines[];
        .tool_native == "Bash"
        and .command_category == "read"
        and .file_path == "README.md"
      )
    and any($lines[];
        .tool_native == "Bash"
        and .command_category == "search"
        and .file_path == "otelcol/config.yaml"
      )
    and any($lines[];
        .tool_native == "Bash"
        and .command_category == "read"
        and .file_path == "docs/design.md"
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: Claude CodeのBashでtool_input由来のcommand_categoryが正規化されません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.tool_native == "Bash") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 5. api_request の token。
  if ! jq -e --arg s "$session_id" '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == $s) | . + {_kind: $r.stream.event_kind}] as $lines
    | any($lines[];
        .source_event == "claude_code.api_request"
        and ._kind == "token_usage"
        and .input_tokens == 2
        and .output_tokens == 1144
        and .cached_input_tokens == 159396
        and .cache_write_input_tokens == 2253
        and .logical_input_tokens == 161651
        and .uncached_input_tokens == 2255
        and .derived_total_tokens == 162795
        and .duration_ms == 17363
        and .normalization_status == "complete"
      )
  ' "$result_file" >/dev/null; then
    echo 'NG: Claude Codeのapi_request tokenが正規化されません' >&2
    jq -r '.data.result[].values[][1] | fromjson | select(.source_event == "claude_code.api_request") | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 6. hook event を unknown_event にしない。
  if ! jq -e --arg s "$session_id" '
    [.data.result[] as $r | $r.values[]?[1] | fromjson | select(.session_id == $s)] as $lines
    | ($lines | length) == 16
    and all($lines[]; .unknown_event != true)
    and ([$lines[] | select(.source_event == "claude_code.hook_execution_start")] | length) == 1
    and ([$lines[] | select(.source_event == "claude_code.hook_execution_complete")] | length) == 1
    and ([$lines[] | select(.source_event == "claude_code.assistant_response")] | length) == 1
    and ([$lines[] | select(.source_event == "claude_code.mcp_server_connection")] | length) == 1
    and ([$lines[] | select(.source_event == "claude_code.retention_sweep")] | length) == 1
    and ([$lines[].event_id] | unique | length) == 16
  ' "$result_file" >/dev/null; then
    echo 'NG: Claude Codeのhook eventがunknown_eventのままか、event_idが重複しています' >&2
    jq -r '[.data.result[].values[][1] | fromjson | {source_event, unknown_event, event_id}] | tostring' "$result_file" >&2 || true
    return 1
  fi

  # 7. 秘匿値・生の内容がLokiへ出ないこと。
  local forbidden
  for forbidden in \
    CONTENT_SHOULD_NOT_SURVIVE \
    sk-fixture-secret-should-not-survive \
    acct-should-not-survive \
    fixture-user@example.invalid \
    b608074f-ffae-4461-aca7-0e353ee77a56 \
    66513436-e0eb-4e0c-b01d-2b34ca8186cd \
    3d1f11a8409e714740773dec90985772a2ac15df4a8d1f57a55aebfab69de396 \
    'rg -n normalization' \
    'git status' \
    '/Users/fixture-user' \
    cost_usd \
    ghostty
  do
    if grep -qF -- "$forbidden" "$result_file"; then
      echo "NG: 禁止値がLokiへ到達しました: $forbidden" >&2
      return 1
    fi
  done
}

run_claude_current_test() {
  query_start="$(( $(date +%s) - 120 ))000000000"
  render_fixture tests/fixtures/claude-current-logs.json "$tmp_dir/claude-current-logs.json"

  curl -fsS -H 'Content-Type: application/json' \
    --data-binary @"$tmp_dir/claude-current-logs.json" \
    http://127.0.0.1:14318/v1/logs

  wait_for_ingestion
  wait_for_fixture_session "c0dea1e5-2b31-4a77-9f10-8fd0a1b2c3d4" 16 || return 1
  assert_claude_current_log_contract
}

"${test_compose[@]}" up -d
wait_for_otlp_endpoint
case "${TELEMETRY_TEST_FOCUS:-}" in
  claude-current) run_claude_current_test; exit $? ;;
  codex-v0149) run_codex_v0149_test; exit $? ;;
  normalization-compat)
    # Query the retry panel before sending broader schema fixtures into Loki.
    python3 -IB tests/normalization-compat.py
    python3 -IB tests/scoped-tool-actions.py --counts-only
    run_claude_current_test
    run_codex_v0149_test
    exit 0
    ;;
esac
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "session-query" ]]; then
  python3 tests/session-query.py
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "confirmed-legacy-actions" ]]; then
  python3 -IB tests/scoped-tool-actions.py
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "measurement-boundaries" ]]; then
  python3 tests/session-query.py --measurement-boundaries
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "completion-boundaries" ]]; then
  python3 tests/session-query.py --completion-boundaries
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "ranking-boundaries" ]]; then
  python3 tests/session-query.py --ranking-boundaries
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "omp" ]]; then
  python3 tests/omp-ingestion.py
  python3 tests/omp-receipt.py --privacy-only
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "omp-receipt" ]]; then
  start_session_health_prometheus
  python3 tests/omp-ingestion.py --acknowledgements-only
  python3 tests/omp-receipt.py
  python3 tests/omp-ingestion.py --health-only
  python3 tests/omp-ingestion.py --receipt-time-only
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "omp-health" ]]; then
  start_session_health_prometheus
  python3 tests/omp-ingestion.py --health
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "omp-reception-time" ]]; then
  start_session_health_prometheus
  python3 tests/omp-ingestion.py --receipt-time-only
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "receiver-health-boundaries" ]]; then
  assert_receiver_health_boundaries
  exit 0
fi
if [[ "${TELEMETRY_TEST_FOCUS:-}" == "omp-privacy-metadata" ]]; then
  assert_stored_privacy_metadata
  exit 0
fi
python3 tests/session-query.py
python3 -IB tests/scoped-tool-actions.py
python3 tests/omp-ingestion.py
assert_collector_runtime_and_storage_scope
python3 -IB tests/normalization-compat.py

if [[ "${TELEMETRY_TEST_FOCUS:-}" == "tokens-cache" ]]; then
  run_tokens_cache_runtime_test
  exit 0
fi

if [[ "${TELEMETRY_TEST_FOCUS:-}" == "session-health" ]]; then
  run_session_health_runtime_test
  exit 0
fi

if [[ "${TELEMETRY_TEST_FOCUS:-}" != final-review-* ]]; then
  run_tokens_cache_runtime_test
fi
query_start="$(( $(date +%s) - 120 ))000000000"

render_fixture tests/fixtures/claude-logs.json "$tmp_dir/claude-logs-base.json"
add_privacy_boundary_cases "$tmp_dir/claude-logs-base.json" "$tmp_dir/claude-privacy-boundary.json"
make_tool_boundary_fixture "$tmp_dir/claude-logs-base.json" "$tmp_dir/claude-tool-boundary.json"
make_missing_tool_inputs_fixture "$tmp_dir/claude-logs-base.json" "$tmp_dir/claude-missing-tool-inputs.json"
make_unsupported_fixture "$tmp_dir/claude-logs-base.json" "$tmp_dir/unsupported-logs.json"
render_fixture tests/fixtures/codex-logs.json "$tmp_dir/codex-logs-base.json"
make_service_name_client_fixture "$tmp_dir/codex-logs-base.json" "$tmp_dir/codex-service-name-client.json"
make_resource_label_fixture "$tmp_dir/codex-logs-base.json" "$tmp_dir/codex-resource-labels.json"
make_patch_allowlist_fixture "$tmp_dir/codex-logs-base.json" "$tmp_dir/codex-patch-allowlist.json"
add_fixture_event_ids "$tmp_dir/codex-logs-base.json" "$tmp_dir/codex-logs.json"
make_final_review_path_fixture \
  "$tmp_dir/claude-logs-base.json" "$tmp_dir/codex-logs-base.json" \
  "$tmp_dir/final-review-path.json"
make_final_review_token_fixture \
  "$tmp_dir/codex-logs-base.json" "$tmp_dir/final-review-token.json"
make_final_review_claude_token_fixture \
  "$tmp_dir/claude-logs-base.json" "$tmp_dir/final-review-claude-token.json"
make_final_review_event_id_fixture \
  "$tmp_dir/claude-logs-base.json" "$tmp_dir/codex-logs-base.json" \
  "$tmp_dir/final-review-event-id.json"
make_final_review_unknown_event_fixture \
  "$tmp_dir/claude-logs-base.json" "$tmp_dir/codex-logs-base.json" \
  "$tmp_dir/final-review-unknown-event.json"
jq --arg duplicate_time "$(( $(date +%s) + 1 ))000000000" '
  (.resourceLogs[].scopeLogs[].logRecords[].timeUnixNano) = $duplicate_time
' "$tmp_dir/codex-logs.json" >"$tmp_dir/codex-logs-duplicate.json"
render_fixture tests/fixtures/claude-metrics.json "$tmp_dir/claude-metrics-base.json"
add_metric_boundary_attributes \
  "$tmp_dir/claude-metrics-base.json" "$tmp_dir/claude-metrics.json" claude_code
render_fixture tests/fixtures/codex-metrics.json "$tmp_dir/codex-metrics-base.json"
add_metric_boundary_attributes \
  "$tmp_dir/codex-metrics-base.json" "$tmp_dir/codex-metrics.json" codex

curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-logs-base.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-privacy-boundary.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-tool-boundary.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-missing-tool-inputs.json" \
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
  --data-binary @"$tmp_dir/codex-patch-allowlist.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/final-review-path.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/final-review-token.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/final-review-claude-token.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/final-review-event-id.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/final-review-unknown-event.json" \
  http://127.0.0.1:14318/v1/logs
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/claude-metrics.json" \
  http://127.0.0.1:14318/v1/metrics
curl -fsS -H 'Content-Type: application/json' \
  --data-binary @"$tmp_dir/codex-metrics.json" \
  http://127.0.0.1:14318/v1/metrics

wait_for_ingestion

case "${TELEMETRY_TEST_FOCUS:-}" in
  final-review-1)
    assert_native_metric_contract
    exit 0
    ;;
  final-review-2)
    assert_final_review_path_contract
    exit 0
    ;;
  final-review-3)
    assert_final_review_token_contract
    exit 0
    ;;
  final-review-4)
    assert_final_review_event_id_contract
    exit 0
    ;;
  final-review-5)
    assert_final_review_unknown_event_contract
    exit 0
    ;;
  final-review)
    assert_native_metric_contract
    assert_final_review_path_contract
    assert_final_review_token_contract
    assert_final_review_event_id_contract
    assert_final_review_unknown_event_contract
    exit 0
    ;;
esac

assert_normalized_logs
assert_overview_query_contract
assert_normalized_log_count
assert_behavior_loki_query_parser
assert_behavior_dashboard_runtime
assert_behavior_promql_parser
assert_behavior_prometheus_runtime
assert_behavior_grafana_provisioning
run_session_health_runtime_test

run_codex_v0149_test || exit 1
run_claude_current_test || exit 1

task5_failures=0
assert_native_metric_contract || task5_failures=1
assert_behavior_native_metric_names || task5_failures=1
assert_claude_exact_session_boundary || task5_failures=1
assert_codex_multi_datapoint_classification || task5_failures=1
assert_native_count_spoof_boundary || task5_failures=1
assert_collector_self_metrics || task5_failures=1
assert_queue_recovery || task5_failures=1

if (( task5_failures != 0 )); then
  exit 1
fi

python3 tests/omp-receipt.py
assert_receiver_health_boundaries
assert_stored_privacy_metadata
