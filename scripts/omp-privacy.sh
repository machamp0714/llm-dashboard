#!/usr/bin/env bash
set -euo pipefail

loki_url=$1
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
end="$(date +%s)"
selector='{agent="omp",schema_version="2"}'

query_count() {
  local query=$1 stamp=$2
  curl -fsS --max-time 12 -G "$loki_url/loki/api/v1/query" \
    --data-urlencode "query=$query" --data-urlencode "time=${stamp}000000000" |
    jq -er 'if .status == "success" and (.data.result | type == "array") then
              [.data.result[].value[1] | tonumber] | add // 0
            else error("Loki count unavailable") end'
}

observed="$(query_count "sum(count_over_time($selector [30d]))" "$end")"
if [[ "$observed" == 0 ]]; then
  echo '  omp schema v2 privacy違反: 形式=0件、値=0件（未受信）'
  exit 0
fi

join='[[:space:]]*:[[:space:]]*'
string='"(?:[^"\\[:cntrl:]]|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*"'
scalar='(?:true|false|0|[1-9][0-9]*|'"$string"')'
keys='agent|client|event_kind|schema_version|source_key|record_key|record_digest|session_key|seq|agent_role|attribution|provider|model|usage_state|input_tokens|cache_read_tokens|cache_write_tokens|output_tokens|total_tokens|logical_input_tokens|uncached_input_tokens|tool_category|operation|detection_source|success|outcome_state|observed_at'
shape='"(?:'"$keys"')"'"$join$scalar"
uuid='"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"'
digest='"[0-9a-f]{64}"'
name='"[A-Za-z0-9][A-Za-z0-9._:+-]{0,120}(?:\[[A-Za-z0-9]{1,6}\])?"'
decimal_through() {
  local max=$1 low=$2 digit i remaining
  local alternatives="[1-9][0-9]{0,$((${#max}-2))}|$max"
  for ((i = 0; i < ${#max}; i++)); do
    digit=${max:i:1}
    if (( digit > (i == 0) )); then
      alternatives+="|${max:0:i}[$((i == 0))-$((digit - 1))]"
      remaining=$((${#max}-i-1))
      if (( remaining )); then alternatives+="[0-9]{$remaining}"; fi
    fi
  done
  printf '(?:%s%s)' "$low" "$alternatives"
}
tokens="$(decimal_through 9223372036854775807 '0|')"
positive_int="$(decimal_through 9223372036854775807 '')"

# Each permitted key must have its own permitted value, even when it has
# the same JSON type as another key. The outer object syntax is checked separately.
fields=(
  '"agent"'"$join"'"omp"'
  '"client"'"$join"'"cli"'
  '"event_kind"'"$join"'"(?:token_usage|tool_activity)"'
  '"schema_version"'"$join"'"2"'
  '"(?:source_key|session_key)"'"$join$uuid"
  '"(?:record_key|record_digest)"'"$join$digest"
  '"(?:seq|observed_at)"'"$join$positive_int"
  '"agent_role"'"$join"'"(?:main|subagent|advisor)"'
  '"attribution"'"$join"'"(?:unknown|observed)"'
  '"(?:provider|model)"'"$join$name"
  '"usage_state"'"$join"'"(?:unknown|observed|invalid)"'
  '"(?:input_tokens|cache_read_tokens|cache_write_tokens|output_tokens|total_tokens|logical_input_tokens|uncached_input_tokens)"'"$join$tokens"
  '"tool_category"'"$join"'"(?:unknown|file|edit|search|shell|web|subagent|skill|mcp)"'
  # Previously stored schema-2 tool classifications remain safe to read.
  '"operation"'"$join"'"(?:unknown|read|write|execute|search|edit|grep|glob|delegate|lsp)"'
  '"detection_source"'"$join"'"(?:unknown|tool_name)"'
  '"success"'"$join"'(?:true|false)'
  '"outcome_state"'"$join"'"(?:unknown|observed)"'
)
object() {
  printf '^[[:space:]]*\{[[:space:]]*%s([[:space:]]*,[[:space:]]*%s)*[[:space:]]*\}[[:space:]]*$' "$1" "$1"
}
shape="$(object "$shape")"
known_values="$(IFS='|'; object "(?:${fields[*]})")"
secret='(?i)"(?:provider|model)"[[:space:]]*:[[:space:]]*"(?:[^"\n]*[._:+-])?(?:api[-_]?key|access[-_]?key|bearer|credential|password|secret|token)(?:[._:+-][^"\n]*)?"|(?i):[[:space:]]*"(?:[^"]*[^"a-z0-9])?sk-[a-z0-9_-]{8,}|(?i):[[:space:]]*"[^"]*(?:akia[a-z0-9]{16}|gh[pousr]_[a-z0-9]{20,})'

window() {
  local slot=$1 stamp=$((end - $1 * 3 * 86400))
  query_count "sum(count_over_time($selector !~ \`$shape\` [3d]))" "$stamp" >"$scratch/shape-$slot"
  query_count "sum(count_over_time($selector |~ \`$shape\` !~ \`$known_values\` [3d]))" "$stamp" >"$scratch/value-$slot"
  query_count "sum(count_over_time($selector |~ \`$known_values\` |~ \`$secret\` [3d]))" "$stamp" >"$scratch/secret-$slot"
}

# Keep two windows in flight, without widening Loki's query limits.
for ((offset = 0; offset < 10; offset += 2)); do
  window "$offset" & first=$!
  window "$((offset+1))" & second=$!
  failed=0
  wait "$first" || failed=1
  wait "$second" || failed=1
  if (( failed )); then
    echo 'NG: Lokiからomp privacy違反件数を取得できません' >&2
    exit 1
  fi
done

shape_count="$(jq -s 'add' "$scratch"/shape-*)"
value_count="$(jq -s 'add' "$scratch"/value-* "$scratch"/secret-*)"
printf '  omp schema v2 privacy違反: 形式=%s件、値=%s件\n' "$shape_count" "$value_count"
(( shape_count + value_count == 0 ))
