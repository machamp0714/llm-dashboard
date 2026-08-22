#!/usr/bin/env bash
set -euo pipefail

dashboard_uids="$(mktemp)"
compose_config="$(mktemp)"
test_compose_config="$(mktemp)"
trap 'rm -f "$dashboard_uids" "$compose_config" "$test_compose_config"' EXIT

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
