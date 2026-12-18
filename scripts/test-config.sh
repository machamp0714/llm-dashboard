#!/usr/bin/env bash
set -euo pipefail

dashboard_uids="$(mktemp)"
compose_config="$(mktemp)"
test_compose_config="$(mktemp)"
task10_tmp_dir="$(mktemp -d)"
trap 'rm -f "$dashboard_uids" "$compose_config" "$test_compose_config"; rm -rf "$task10_tmp_dir"' EXIT

task10_failures=0
task10_fake_bin="$task10_tmp_dir/bin"
task10_fake_log="$task10_tmp_dir/calls.log"
task10_real_codex_path="$(type -P codex || true)"
task10_codex_doctor_json="$task10_tmp_dir/codex-doctor.json"
mkdir -p "$task10_fake_bin"

if [[ -n "$task10_real_codex_path" ]]; then
  if [[ "$task10_real_codex_path" == "$task10_fake_bin/"* ]]; then
    echo 'NG: strict OTel config検証がfake Codex CLIを参照しています' >&2
    task10_failures=1
  elif ! "$task10_real_codex_path" --strict-config \
    -c 'otel.log_user_prompt=false' \
    -c 'otel.exporter={otlp-grpc={endpoint="http://localhost:4317"}}' \
    -c 'otel.metrics_exporter={otlp-grpc={endpoint="http://localhost:4317"}}' \
    doctor --json >"$task10_codex_doctor_json"; then
    echo 'NG: 実Codex CLIがstrict OTel configを受理しません' >&2
    task10_failures=1
  elif ! jq -e '.checks["config.load"].status == "ok"' \
    "$task10_codex_doctor_json" >/dev/null; then
    echo 'NG: 実Codex CLIのconfig.loadがokではありません' >&2
    task10_failures=1
  else
    echo "Codex strict config validation: OK（${task10_real_codex_path}）"
  fi
else
  echo 'Codex strict config validation: SKIP（codex commandなし）'
fi

if ! python3 - codex-config-snippet.toml <<'PY'
import sys
import tomllib

with open(sys.argv[1], "rb") as handle:
    document = tomllib.load(handle)

expected_exporter = {
    "otlp-grpc": {
        "endpoint": "http://localhost:4317",
    },
}
assert set(document) == {"otel"}
assert document["otel"] == {
    "log_user_prompt": False,
    "exporter": expected_exporter,
    "metrics_exporter": expected_exporter,
}
PY
then
  echo 'NG: Codex manual merge snippetのTOML構造・privacy・OTLP endpointが不正です' >&2
  task10_failures=1
fi

if ! jq -e '
  keys == ["env"]
  and .env == {
    "CLAUDE_CODE_ENABLE_TELEMETRY": "1",
    "OTEL_METRICS_EXPORTER": "otlp",
    "OTEL_LOGS_EXPORTER": "otlp",
    "OTEL_EXPORTER_OTLP_PROTOCOL": "grpc",
    "OTEL_EXPORTER_OTLP_ENDPOINT": "http://localhost:4317",
    "OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE": "cumulative",
    "OTEL_METRIC_EXPORT_INTERVAL": "10000",
    "OTEL_LOG_TOOL_DETAILS": "1"
  }
' claude-settings-snippet.json >/dev/null; then
  echo 'NG: Claude設定snippetの既存env key/valueまたはJSON境界が壊れています' >&2
  task10_failures=1
fi

if ! ruby -e '
  makefile = File.read("Makefile")
  smoke = File.read("scripts/smoke.sh")
  abort unless makefile.match?(/^smoke-live:\n\tbash scripts\/smoke\.sh live$/)
  abort unless smoke.include?(%q{claude -p "reply with the single word: pong"})
  abort unless smoke.include?(%q{codex exec --sandbox read-only --skip-git-repo-check "Reply with the single word: pong"})
  abort unless smoke.include?(%q{make --no-print-directory smoke})
'; then
  echo 'NG: smoke-liveの明示targetまたは固定headless commandがありません' >&2
  task10_failures=1
fi

cat >"$task10_fake_bin/docker" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'docker %s\n' "$*" >>"$TASK10_FAKE_LOG"

if [[ "${1-}" != "compose" ]]; then
  exit 90
fi

case "${2-}" in
  ps)
    if [[ "$*" == *"--format json"* ]]; then
      health=healthy
      [[ "${TASK10_FAKE_SCENARIO-}" == "unhealthy" ]] && health=unhealthy
      printf '%s\n' \
        '{"Service":"otelcol","State":"running","Health":""}' \
        '{"Service":"prometheus","State":"running","Health":"healthy"}' \
        "{\"Service\":\"loki\",\"State\":\"running\",\"Health\":\"$health\"}" \
        '{"Service":"grafana","State":"running","Health":"healthy"}'
    else
      printf '%s\n' 'NAME             SERVICE      STATUS' 'fake-otelcol     otelcol      Up'
    fi
    ;;
  port)
    case "${3-}:${4-}" in
      otelcol:13133) printf '%s\n' '127.0.0.1:13133' ;;
      prometheus:9090) printf '%s\n' '127.0.0.1:9090' ;;
      loki:3100) printf '%s\n' '127.0.0.1:3100' ;;
      grafana:3000) printf '%s\n' '127.0.0.1:3005' ;;
      *) exit 91 ;;
    esac
    ;;
  *) exit 92 ;;
esac
SH

cat >"$task10_fake_bin/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf 'curl %s\n' "$*" >>"$TASK10_FAKE_LOG"
arguments="$*"
scenario="${TASK10_FAKE_SCENARIO-}"

if [[ "$arguments" == *':13133/'* ]]; then
  [[ "$scenario" == "collector-health-failure" ]] && exit 95
  printf '%s\n' 'Server available'
elif [[ "$arguments" == *':9090/-/ready'* ]]; then
  [[ "$scenario" == "prometheus-health-failure" ]] && exit 95
  printf '%s\n' 'Prometheus Server is Ready.'
elif [[ "$arguments" == *':3100/ready'* ]]; then
  [[ "$scenario" == "loki-health-failure" ]] && exit 95
  printf '%s\n' 'ready'
elif [[ "$arguments" == *':3005/api/health'* ]]; then
  [[ "$scenario" == "grafana-health-failure" ]] && exit 95
  printf '%s\n' '{"database":"ok","version":"11.4.0"}'
elif [[ "$arguments" == *'/api/v1/label/__name__/values'* ]]; then
  if [[ "$scenario" == "api-failure" ]]; then
    printf '%s\n' '{"status":"error","errorType":"internal","error":"fixture"}'
  elif [[ "$scenario" == "unreceived" ]]; then
    printf '%s\n' '{"status":"success","data":[]}'
  else
    printf '%s\n' '{"status":"success","data":["claude_code_token_usage_tokens_total","codex_api_request_total","agent_telemetry_events_total","otelcol_process_uptime"]}'
  fi
elif [[ "$arguments" == *'/loki/api/v1/query'* && "$arguments" == *'schema_version="2"'* ]]; then
  fixture=''
  case "$scenario" in
    privacy-omp-safe) fixture='{"agent":"omp","schema_version":"2","model":"desk-telemetry","seq":1}' ;;
    privacy-omp-path) fixture='{"agent":"omp","schema_version":"2","model":"/fixture/local/path","seq":1}' ;;
    privacy-omp-title) fixture='{"agent":"omp","schema_version":"2","title":"fixture","seq":1}' ;;
  esac
  count=0
  if [[ -n "$fixture" ]]; then
    query='' stamp=''
    for argument in "$@"; do
      case "$argument" in
        query=*) query=${argument#query=} ;;
        time=*000000000) stamp=${argument#time=}; stamp=${stamp%000000000} ;;
      esac
    done
    [[ "$stamp" =~ ^[0-9]+$ && "$query" =~ \ \[([0-9]+)s\]\)\)$ ]] || exit 96
    range_seconds=${BASH_REMATCH[1]}
    # Loki evaluates a range as (start, end]; the fixture belongs to one day.
    if (( stamp - range_seconds < TASK10_OMP_FIXTURE_TIME && TASK10_OMP_FIXTURE_TIME <= stamp )); then
      count="$(ruby - "$fixture" "$query" <<'RUBY'
fixture, query = ARGV
# These fixtures have the same safe dimensions regardless of their body.
line = query.include?(" | line_format ") ? '"agent":"omp" "schema_version":"2" ' : fixture
conditions = query.scan(/(!~|\|~)\s*`([^`]*)`/)
puts conditions.all? { |operator, pattern| Regexp.new(pattern).match?(line) == (operator == "|~") } ? 1 : 0
RUBY
)"
    fi
  fi
  if [[ "$count" == 1 ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"1"]}]}}'
  else
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}'
  fi
elif [[ "$arguments" == *'/loki/api/v1/query'* && "$arguments" == *'|~'* && "$scenario" == privacy-* ]]; then
  case "$scenario" in
    privacy-key-raw-exact) fixture='{"raw":"redacted"}' ;;
    privacy-key-raw-prefix) fixture='{"vendor.raw_tool_output":"redacted"}' ;;
    privacy-key-raw-prompt) fixture='{"source.raw-prompt":"redacted"}' ;;
    privacy-key-user-prompt) fixture='{"user.prompt":"redacted"}' ;;
    privacy-key-tool-output) fixture='{"tool.output":"redacted"}' ;;
    privacy-key-tool-detail) fixture='{"tool-detail":"redacted"}' ;;
    privacy-key-tool-args) fixture='{"tool.args":"redacted"}' ;;
    privacy-key-tool-arguments) fixture='{"tool-arguments":"redacted"}' ;;
    privacy-key-tool-parameters) fixture='{"tool.parameters":"redacted"}' ;;
    privacy-key-tool-command) fixture='{"tool.command":"redacted"}' ;;
    privacy-key-tool-patch) fixture='{"tool.patch":"redacted"}' ;;
    privacy-key-request) fixture='{"http.request-body":"redacted"}' ;;
    privacy-key-response) fixture='{"http.response.body":"redacted"}' ;;
    privacy-key-error-detail) fixture='{"error.detail":"redacted"}' ;;
    privacy-key-error-message) fixture='{"error-message":"redacted"}' ;;
    privacy-key-user-id) fixture='{"identity.user-id":"redacted"}' ;;
    privacy-key-account-id) fixture='{"account.id":"redacted"}' ;;
    privacy-key-org-id) fixture='{"org-id":"redacted"}' ;;
    privacy-key-tenant-id) fixture='{"auth.tenant_id":"redacted"}' ;;
    privacy-key-user-bare) fixture='{"user":"redacted"}' ;;
    privacy-key-account-bare) fixture='{"account":"redacted"}' ;;
    privacy-key-organization-bare) fixture='{"organization":"redacted"}' ;;
    privacy-key-tenant-bare) fixture='{"tenant":"redacted"}' ;;
    privacy-key-username) fixture='{"username":"redacted"}' ;;
    privacy-key-user-account-uuid) fixture='{"user_account_uuid":"redacted"}' ;;
    privacy-key-organization-uuid) fixture='{"organization_uuid":"redacted"}' ;;
    privacy-key-patch-content) fixture='{"patch_content":"redacted"}' ;;
    privacy-key-raw-patch-content) fixture='{"raw_patch_content":"redacted"}' ;;
    privacy-key-secret) fixture='{"auth.client-secret":"redacted"}' ;;
    privacy-key-token) fixture='{"auth.access-token":"redacted"}' ;;
    privacy-key-credential) fixture='{"auth.credential":"redacted"}' ;;
    privacy-key-password) fixture='{"password":"redacted"}' ;;
    privacy-key-bearer) fixture='{"http.bearer":"redacted"}' ;;
    privacy-key-access-key) fixture='{"aws.access-key":"redacted"}' ;;
    privacy-value-unix-path) fixture='{"note":"/Users/alice/repository/file.txt"}' ;;
    privacy-value-windows-path) fixture='{"note":"C:\\Users\\alice\\repository\\file.txt"}' ;;
    privacy-value-unc-path) fixture='{"note":"\\\\server\\share\\file.txt"}' ;;
    privacy-value-rooted-backslash) fixture='{"note":"\\rooted\\file.txt"}' ;;
    privacy-value-file-uri) fixture='{"note":"file:///Users/alice/repository/file.txt"}' ;;
    privacy-value-remote-file-uri) fixture='{"note":"file://server/share/file.txt"}' ;;
    privacy-value-sk) fixture='{"note":"sk-fixture123456789"}' ;;
    privacy-value-segment-sk) fixture='{"note":"src/sk-fixture123456789/file.txt"}' ;;
    privacy-value-api-key) fixture='{"note":"api-key=fixture123456"}' ;;
    privacy-value-password) fixture='{"note":"password=fixture123456"}' ;;
    privacy-value-bearer) fixture='{"note":"Bearer fixture123456"}' ;;
    privacy-value-aws) fixture='{"note":"AKIAABCDEFGHIJKLMNOP"}' ;;
    privacy-value-github) fixture='{"note":"ghp_abcdefghijklmnopqrst"}' ;;
    privacy-value-email) fixture='{"note":"alice@example.com"}' ;;
    privacy-safe) fixture='{"event_id":"hash","event_id_basis":"derived","source_event":"event","normalization_status":"ok","session_id":"opaque","turn_id":"opaque","success":true,"event_timestamp":1,"model":"gpt","workspace":"repo","workspace_basis":"resource","originator":"cli","session_source":"exec","duration_ms":1,"app_version":"1","approval_policy":"ask","sandbox_policy":"read-only","approval_decision":"approved","attempt":1,"usage_scope":"model_response","input_tokens":8,"cached_input_tokens":4,"cache_write_input_tokens":2,"output_tokens":3,"reasoning_output_tokens":1,"reported_total_tokens":11,"logical_input_tokens":12,"uncached_input_tokens":8,"derived_total_tokens":15,"operation":"search","tool_native":"Search","file_path":"src/main.rb","target_paths":["src/main.rb"],"path_scope":"relative_tail","reference_confidence":"exact","search_pattern":"literal","command_category":"shell","detection_source":"native","targets_truncated":false}' ;;
    privacy-safe-risk-adaptive) fixture='{"skill_name":"risk-adaptive-engineering"}' ;;
    privacy-safe-tasks-keeper) fixture='{"agent_name":"tasks-keeper"}' ;;
    privacy-omp-*) fixture='{}' ;;
    *) exit 96 ;;
  esac

  if ruby - "$fixture" "$@" <<'RUBY'
fixture = ARGV.shift
query_arg = ARGV.find { |argument| argument.start_with?("query=") }
exit 2 if query_arg.nil?
match = query_arg.delete_prefix("query=").match(/\|~\s*`(.*?)`\s*\[30d\]/)
exit 2 if match.nil?
exit Regexp.new(match[1]).match?(fixture) ? 0 : 1
RUBY
  then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"1"]}]}}'
  else
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}'
  fi
elif [[ "$arguments" == *'/loki/api/v1/query'* ]]; then
  if [[ "$scenario" == "loki-api-failure" ]]; then
    printf '%s\n' '{"status":"error","errorType":"internal","error":"fixture"}'
  elif [[ "$scenario" == "unreceived" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}'
  else
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{"agent":"claude_code"},"value":[1787440000,"3"]},{"metric":{"agent":"codex"},"value":[1787440000,"4"]}]}}'
  fi
else
  exit 93
fi
SH

for command_name in claude codex sleep; do
  cat >"$task10_fake_bin/$command_name" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s %s\n' "$(basename "$0")" "$*" >>"$TASK10_FAKE_LOG"
exit 94
SH
done
chmod +x "$task10_fake_bin"/*

run_task10_make() {
  local scenario=$1
  local target=$2
  local output_file=$3
  : >"$task10_fake_log"
  PATH="$task10_fake_bin:$PATH" \
    TASK10_FAKE_LOG="$task10_fake_log" \
    TASK10_FAKE_SCENARIO="$scenario" \
    TASK10_OMP_FIXTURE_TIME="$(date +%s)" \
    make --no-print-directory "$target" >"$output_file" 2>&1
}

unreceived_output="$task10_tmp_dir/unreceived.out"
if ! run_task10_make unreceived smoke "$unreceived_output"; then
  echo 'NG: make smokeが未受信dataを成功として扱いません' >&2
  sed -n '1,120p' "$unreceived_output" >&2
  task10_failures=1
elif ! grep -q '未受信' "$unreceived_output"; then
  echo 'NG: make smokeのsummaryが未受信dataを明示しません' >&2
  task10_failures=1
fi
if grep -Eq '^(claude|codex|sleep) ' "$task10_fake_log"; then
  echo 'NG: make smokeがLLM clientまたは15秒待機を実行しました' >&2
  task10_failures=1
fi

names_output="$task10_tmp_dir/names.out"
if ! run_task10_make unreceived names "$names_output"; then
  echo 'NG: make namesがprefix未受信を成功として扱いません' >&2
  task10_failures=1
else
  for prefix in claude_code codex agent_telemetry otelcol; do
    if ! grep -q "$prefix.*未受信" "$names_output"; then
      echo "NG: make namesが${prefix}未受信を区別しません" >&2
      task10_failures=1
    fi
  done
fi

for scenario in unhealthy api-failure; do
  failure_output="$task10_tmp_dir/$scenario.out"
  if run_task10_make "$scenario" smoke "$failure_output"; then
    echo "NG: make smokeが${scenario}を失敗として扱いません" >&2
    task10_failures=1
  fi
done

for scenario in \
  collector-health-failure prometheus-health-failure loki-health-failure grafana-health-failure \
  loki-api-failure; do
  failure_output="$task10_tmp_dir/$scenario.out"
  if run_task10_make "$scenario" smoke "$failure_output"; then
    echo "NG: make smokeが${scenario}を失敗として扱いません" >&2
    task10_failures=1
  fi
done

privacy_failure_scenarios=(
  privacy-key-raw-exact privacy-key-raw-prefix privacy-key-raw-prompt privacy-key-user-prompt
  privacy-key-tool-output privacy-key-tool-detail privacy-key-tool-args privacy-key-tool-arguments
  privacy-key-tool-parameters privacy-key-tool-command privacy-key-tool-patch
  privacy-key-request privacy-key-response privacy-key-error-detail privacy-key-error-message
  privacy-key-user-id privacy-key-account-id privacy-key-org-id privacy-key-tenant-id
  privacy-key-user-bare privacy-key-account-bare privacy-key-organization-bare privacy-key-tenant-bare
  privacy-key-username privacy-key-user-account-uuid privacy-key-organization-uuid
  privacy-key-patch-content privacy-key-raw-patch-content
  privacy-key-secret privacy-key-token privacy-key-credential privacy-key-password
  privacy-key-bearer privacy-key-access-key
  privacy-value-unix-path privacy-value-windows-path privacy-value-unc-path
  privacy-value-rooted-backslash privacy-value-file-uri privacy-value-remote-file-uri
  privacy-value-sk privacy-value-segment-sk privacy-value-api-key
  privacy-value-password privacy-value-bearer privacy-value-aws privacy-value-github privacy-value-email
  privacy-omp-path privacy-omp-title
)
for scenario in "${privacy_failure_scenarios[@]}"; do
  failure_output="$task10_tmp_dir/$scenario.out"
  if run_task10_make "$scenario" smoke "$failure_output"; then
    echo "NG: make smokeが${scenario}を失敗として扱いません" >&2
    task10_failures=1
  else
    case "$scenario" in
      privacy-omp-path) expected='  本文: 形式=0件、値=1件' ;;
      privacy-omp-title) expected='  本文: 形式=1件、値=0件' ;;
      *) expected='' ;;
    esac
    if [[ -n "$expected" ]]; then
      if ! grep -Fxq "$expected" "$failure_output"; then
        echo "NG: make smokeが${scenario}の違反分類と件数を報告しません" >&2
        task10_failures=1
      fi
    elif ! grep -Eq 'privacy.*1件|1件.*privacy' "$failure_output"; then
      echo "NG: make smokeが${scenario}の件数だけを報告しません" >&2
      task10_failures=1
    fi
  fi
done

for scenario in privacy-safe privacy-safe-risk-adaptive privacy-safe-tasks-keeper privacy-omp-safe; do
  privacy_safe_output="$task10_tmp_dir/$scenario.out"
  if ! run_task10_make "$scenario" smoke "$privacy_safe_output"; then
    echo "NG: make smokeがsafe fieldをprivacy違反として扱います: $scenario" >&2
    sed -n '1,120p' "$privacy_safe_output" >&2
    task10_failures=1
  elif ! grep -q '禁止key/valueなし' "$privacy_safe_output" ||
       { [[ "$scenario" == privacy-omp-safe ]] && ! grep -Fxq '  本文: 形式=0件、値=0件' "$privacy_safe_output"; }; then
    echo "NG: make smokeがsafe fieldのprivacy監査成功を報告しません: $scenario" >&2
    task10_failures=1
  fi
done

names_failure_output="$task10_tmp_dir/names-api-failure.out"
if run_task10_make api-failure names "$names_failure_output"; then
  echo 'NG: make namesがPrometheus API failureを成功として扱います' >&2
  task10_failures=1
fi

if [[ "${CONFIG_TEST_FOCUS:-}" == "task10" ]]; then
  if (( task10_failures != 0 )); then
    exit 1
  fi
  echo 'Task 10 config/smoke契約: OK'
  exit 0
fi

if (( task10_failures != 0 )); then
  exit 1
fi

docker compose config --format json >"$compose_config"
docker compose -p cc-telemetry-test -f tests/compose.yml config --format json \
  >"$test_compose_config"

if ! jq -e '
  all(.services.otelcol.ports[]?; .target != 8888)
  and any(.services.otelcol.volumes[]?; .target == "/var/lib/otelcol")
' "$compose_config" >/dev/null; then
  echo 'Collector内部メトリクスがhost公開されているか、永続data mountがありません' >&2
  exit 1
fi

if ! jq -e '
  .services.otelcol.user == "10001:10001"
  and .services["otelcol-storage-init"].user == "0:0"
  and .services["otelcol-storage-init"].network_mode == "none"
  and .services["otelcol-storage-init"].read_only == true
  and (.services["otelcol-storage-init"].cap_drop | index("ALL") != null)
  and (.services["otelcol-storage-init"].cap_add | sort == ["CHOWN", "DAC_OVERRIDE"])
  and (.services["otelcol-storage-init"].command[-1] | contains("mkdir -p /var/lib/otelcol/storage"))
  and (.services["otelcol-storage-init"].command[-1] | contains("chown 10001:10001 /var/lib/otelcol/storage"))
  and ((.services["otelcol-storage-init"].command[-1] | contains("chown -R")) | not)
  and (.services["otelcol-storage-init"].security_opt | index("no-new-privileges:true") != null)
  and .services.otelcol.depends_on["otelcol-storage-init"].condition
    == "service_completed_successfully"
' "$compose_config" >/dev/null \
  || ! jq -e '
    .services["otelcol-test"].user == "10001:10001"
    and .services["otelcol-storage-init"].user == "0:0"
    and .services["otelcol-storage-init"].network_mode == "none"
    and .services["otelcol-storage-init"].read_only == true
    and (.services["otelcol-storage-init"].cap_drop | index("ALL") != null)
    and (.services["otelcol-storage-init"].cap_add | sort == ["CHOWN", "DAC_OVERRIDE"])
    and (.services["otelcol-storage-init"].command[-1] | contains("mkdir -p /var/lib/otelcol/storage"))
    and (.services["otelcol-storage-init"].command[-1] | contains("chown 10001:10001 /var/lib/otelcol/storage"))
    and ((.services["otelcol-storage-init"].command[-1] | contains("chown -R")) | not)
    and (.services["otelcol-storage-init"].security_opt | index("no-new-privileges:true") != null)
    and .services["otelcol-test"].depends_on["otelcol-storage-init"].condition
      == "service_completed_successfully"
  ' "$test_compose_config" >/dev/null; then
  echo 'Collector UID 10001またはstorage限定one-shot初期化の境界がありません' >&2
  exit 1
fi

if ! jq -e '
  ((.services["otelcol-test"].networks.default.aliases // []) | index("otelcol")) != null
' "$test_compose_config" >/dev/null; then
  echo '隔離Prometheusが実configのotelcol targetを解決するnetwork aliasがありません' >&2
  exit 1
fi

if ! ruby -ryaml -e '
  pipelines = YAML.safe_load_file("otelcol/config.yaml", aliases: true).dig("service", "pipelines")
  expected_native = {
    "receivers" => ["otlp"],
    "processors" => ["filter/drop_omp", "filter/drop_reserved_count_metric",
      "transform/classify_metrics", "transform/sanitize_metrics", "batch"],
    "exporters" => ["prometheus"]
  }
  expected_count = {
    "receivers" => ["count/normalized_logs"],
    "processors" => ["transform/rebuild_count_metrics", "filter/drop_invalid_count_metrics", "batch"],
    "exporters" => ["prometheus"]
  }
  exit(pipelines["metrics/native"] == expected_native \
    && pipelines["metrics/count"] == expected_count \
    && !pipelines.key?("metrics") ? 0 : 1)
'; then
  echo 'OTLP native metricsとcount connectorが独立したpipelineではありません' >&2
  exit 1
fi

docker run --rm \
  -v "$PWD/otelcol:/etc/otelcol:ro" \
  "${OTELCOL_IMAGE:-otel/opentelemetry-collector-contrib:0.116.1}" \
  validate \
  --config=file:/etc/otelcol/config.yaml \
  --config=file:/etc/otelcol/normalization.yaml

docker run --rm \
  -v "$PWD/loki/config.yaml:/etc/loki/config.yaml:ro" \
  "${LOKI_IMAGE:-grafana/loki:3.3.2}" \
  -config.file=/etc/loki/config.yaml -verify-config=true

docker run --rm \
  --entrypoint=/bin/promtool \
  -v "$PWD/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro" \
  "${PROMETHEUS_IMAGE:-prom/prometheus:v3.1.0}" \
  check config /etc/prometheus/prometheus.yml >/dev/null

if ! ruby -ryaml -e '
  jobs = YAML.safe_load_file("prometheus/prometheus.yml").fetch("scrape_configs")
  targets_by_job = jobs.to_h do |job|
    targets = Array(job["static_configs"]).flat_map { |config| Array(config["targets"]) }
    [job["job_name"], targets]
  end
  expected = {
    "otel-collector" => "otelcol:8889",
    "otel-collector-internal" => "otelcol:8888",
    "loki" => "loki:3100",
    "prometheus" => "prometheus:9090"
  }
  exit(expected.all? { |job, target| targets_by_job.fetch(job, []).include?(target) } ? 0 : 1)
'; then
  echo 'Prometheusに4 componentの実scrape targetがありません' >&2
  exit 1
fi

find grafana/provisioning/dashboards -name '*.json' -print0 \
  | xargs -0 -n1 jq -e . >/dev/null

find grafana/provisioning/dashboards -name '*.json' -print0 \
  | xargs -0 -n1 jq -r '.uid // empty' >"$dashboard_uids"

if duplicate_uids="$(sort "$dashboard_uids" | uniq -d)"; [[ -n "$duplicate_uids" ]]; then
  printf '重複した dashboard UID:\n%s\n' "$duplicate_uids" >&2
  exit 1
fi

while IFS= read -r container_path; do
  local_path="${container_path#/etc/grafana/provisioning/}"
  if [[ "$local_path" == "$container_path" ]] || [[ ! -d "grafana/provisioning/$local_path" ]]; then
    printf 'dashboard provisioning directory が存在しません: %s\n' "$container_path" >&2
    exit 1
  fi
done < <(awk '/^[[:space:]]*path:[[:space:]]*/ { sub(/^[[:space:]]*path:[[:space:]]*/, ""); print }' \
  grafana/provisioning/dashboards/*.yml)
