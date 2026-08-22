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
mkdir -p "$task10_fake_bin"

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
elif [[ "$arguments" == *'/loki/api/v1/query'* && "$arguments" == *'raw_tool_output'* && "$arguments" == *'access_token'* ]]; then
  if [[ "$scenario" == "privacy-sensitive-key" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"5"]}]}}'
  elif [[ "$scenario" == "privacy-prefixed-key" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"4"]}]}}'
  elif [[ "$scenario" == "privacy-violation" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"2"]}]}}'
  else
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}'
  fi
elif [[ "$arguments" == *'/loki/api/v1/query'* && "$arguments" == *'request_body'* ]]; then
  if [[ "$scenario" == "privacy-prefixed-key" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"4"]}]}}'
  elif [[ "$scenario" == "privacy-violation" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"2"]}]}}'
  else
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}'
  fi
elif [[ "$arguments" == *'/loki/api/v1/query'* && "$arguments" == *'tool_output'* ]]; then
  if [[ "$scenario" == "privacy-violation" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"2"]}]}}'
  else
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[]}}'
  fi
elif [[ "$arguments" == *'/loki/api/v1/query'* && "$arguments" == *'sk-'* ]]; then
  if [[ "$scenario" == "privacy-value" ]]; then
    printf '%s\n' '{"status":"success","data":{"resultType":"vector","result":[{"metric":{},"value":[1787440000,"3"]}]}}'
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

for scenario in unhealthy api-failure privacy-violation; do
  failure_output="$task10_tmp_dir/$scenario.out"
  if run_task10_make "$scenario" smoke "$failure_output"; then
    echo "NG: make smokeが${scenario}を失敗として扱いません" >&2
    task10_failures=1
  fi
done
if ! grep -Eq 'privacy.*2件|2件.*privacy' "$task10_tmp_dir/privacy-violation.out"; then
  echo 'NG: make smokeがprivacy違反件数だけを報告しません' >&2
  task10_failures=1
fi

for scenario in \
  collector-health-failure prometheus-health-failure loki-health-failure grafana-health-failure \
  loki-api-failure privacy-value privacy-prefixed-key privacy-sensitive-key; do
  failure_output="$task10_tmp_dir/$scenario.out"
  if run_task10_make "$scenario" smoke "$failure_output"; then
    echo "NG: make smokeが${scenario}を失敗として扱いません" >&2
    task10_failures=1
  fi
done
if ! grep -Eq 'privacy.*3件|3件.*privacy' "$task10_tmp_dir/privacy-value.out"; then
  echo 'NG: make smokeがabsolute path・secret/email値の違反件数を報告しません' >&2
  task10_failures=1
fi
if ! grep -Eq 'privacy.*4件|4件.*privacy' "$task10_tmp_dir/privacy-prefixed-key.out"; then
  echo 'NG: make smokeがprefix付きraw keyの違反件数を報告しません' >&2
  task10_failures=1
fi
if ! grep -Eq 'privacy.*5件|5件.*privacy' "$task10_tmp_dir/privacy-sensitive-key.out"; then
  echo 'NG: make smokeがraw tool detail・token keyの違反件数を報告しません' >&2
  task10_failures=1
fi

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
  pipelines = YAML.safe_load_file("otelcol/config.yaml").dig("service", "pipelines")
  expected_native = {
    "receivers" => ["otlp"],
    "processors" => ["filter/drop_reserved_count_metric", "transform/classify_metrics", "transform/sanitize_metrics", "batch"],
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
