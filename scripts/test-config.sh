#!/usr/bin/env bash
set -euo pipefail

dashboard_uids="$(mktemp)"
trap 'rm -f "$dashboard_uids"' EXIT

docker compose config >/dev/null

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
