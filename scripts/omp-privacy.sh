#!/usr/bin/env bash
set -euo pipefail

loki_url=$1
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
end="$(date +%s)"
day=86400
days=30
selector='{agent="omp",schema_version="2"}'

query_count() {
  local query=$1 stamp=$2
  curl -qfs --max-time 12 -G "$loki_url/loki/api/v1/query" \
    --data-urlencode "query=$query" --data-urlencode "time=${stamp}000000000" |
    jq -er 'if .status == "success" and (.data.result | type == "array") then
              [.data.result[].value[1] | tonumber] | add // 0
            else error("Loki count unavailable") end' 2>/dev/null
}

join='[[:space:]]*:[[:space:]]*'
string='"(?:[^"\\[:cntrl:]]|\\(?:["\\/bfnrt]|u[0-9A-Fa-f]{4}))*"'
scalar='(?:true|false|0|[1-9][0-9]*|'"$string"')'
keys='agent|client|event_kind|schema_version|source_key|record_key|record_digest|session_key|seq|agent_role|attribution|provider|model|usage_state|input_tokens|cache_read_tokens|cache_write_tokens|output_tokens|total_tokens|logical_input_tokens|uncached_input_tokens|tool_category|operation|detection_source|success|outcome_state|observed_at'
shape='"(?:'"$keys"')"'"$join$scalar"
uuid='"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"'
digest='"[0-9a-f]{64}"'
name='"[A-Za-z0-9][A-Za-z0-9._:-]{0,127}"'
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
categories='unknown|file|edit|search|shell|web|subagent|skill|mcp'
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
  '"tool_category"'"$join"'"(?:'"$categories"')"'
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
secret='(?i)"(?:provider|model)"[[:space:]]*:[[:space:]]*"(?:[^"\n]*[._:-])?(?:api[-_]?key|access[-_]?key|bearer|credential|password|secret|token|sk)(?:[._:-][^"\n]*)?"|(?i):[[:space:]]*"(?:[^"]*[^"a-z0-9])?sk-[a-z0-9_-]{8,}|(?i):[[:space:]]*"[^"]*(?:akia[a-z0-9]{16}|gh[pousr]_[a-z0-9]{20,})'

# Only the configured bounded Loki dimensions are allowed outside the body.
# Loki 3.3 includes both stream labels and structured metadata in the template
# map (colliding metadata gets an _extracted suffix). Scan both before any JSON
# parser stage. %q keeps stored quotes and delimiters inside their own fields,
# and only the aggregate counts leave Loki.
dimension_rules=(
  'agent=omp'
  'client=cli'
  'event_kind=token_usage|tool_activity'
  'schema_version=2'
  "tool_category=$categories"
  'success=true|false'
  # Loki's distributor formats zero-based shard numbers as decimal ints.
  "__stream_shard__=0|$positive_int"
)
dimension_keys=()
dimension_fields=()
for rule in "${dimension_rules[@]}"; do
  dimension_keys+=("${rule%%=*}")
  dimension_fields+=("\"${rule%%=*}\":\"(?:${rule#*=})\" ")
done
dimension_shape="$(IFS='|'; printf '^(?:"(?:%s)":%s )*$' "${dimension_keys[*]}" '"(?:[^"\\]|\\.)*"')"
dimension_values="$(IFS='|'; printf '^(?:%s)*$' "${dimension_fields[*]}")"
dimensions="$selector | line_format \`{{ range \$key, \$value := . }}{{ printf \"%q:%q \" \$key \$value }}{{ end }}\`"

window() {
  local slot=$1 stamp=$((end - $1 * day)) observed shape_count value_count secret_count
  local dimension_shape_count dimension_value_count range="[${day}s]"
  if ! observed="$(query_count "sum(count_over_time($selector $range))" "$stamp")"; then
    printf 'unknown\n' >"$scratch/failed-$slot"
  elif (( observed == 0 )); then
    printf '0 0 0 0\n' >"$scratch/done-$slot"
  elif shape_count="$(query_count "sum(count_over_time($selector !~ \`$shape\` $range))" "$stamp")" &&
       value_count="$(query_count "sum(count_over_time($selector |~ \`$shape\` !~ \`$known_values\` $range))" "$stamp")" &&
       secret_count="$(query_count "sum(count_over_time($selector |~ \`$known_values\` |~ \`$secret\` $range))" "$stamp")" &&
       dimension_shape_count="$(query_count "sum(count_over_time($dimensions !~ \`$dimension_shape\` $range))" "$stamp")" &&
       dimension_value_count="$(query_count "sum(count_over_time($dimensions |~ \`$dimension_shape\` !~ \`$dimension_values\` $range))" "$stamp")"; then
    printf '%d %d %d %d\n' "$shape_count" "$((value_count + secret_count))" \
      "$dimension_shape_count" "$dimension_value_count" >"$scratch/done-$slot"
  else
    printf '%s\n' "$observed" >"$scratch/failed-$slot"
  fi
}

# LogQL range selectors cover (start, end]; adjacent windows neither overlap nor leave gaps.
for ((offset = 0; offset < days; offset += 2)); do
  window "$offset" & first=$!
  window "$((offset+1))" & second=$!
  wait "$first"
  wait "$second"
done

utc() {
  jq -n -r --argjson stamp "$1" '$stamp | todateiso8601'
}

shape_count=0
value_count=0
dimension_shape_count=0
dimension_value_count=0
audited=0
printf '  omp schema v2 保存後監査: (%s, %s]（30日）\n' "$(utc "$((end - days * day))")" "$(utc "$end")"
for ((offset = 0; offset < days; offset++)); do
  if [[ -f "$scratch/done-$offset" ]]; then
    read -r shape_found value_found dimension_shape_found dimension_value_found <"$scratch/done-$offset"
    shape_count=$((shape_count + shape_found))
    value_count=$((value_count + value_found))
    dimension_shape_count=$((dimension_shape_count + dimension_shape_found))
    dimension_value_count=$((dimension_value_count + dimension_value_found))
    audited=$((audited + 1))
  else
    stamp=$((end - offset * day))
    read -r count <"$scratch/failed-$offset"
    if [[ "$count" == unknown ]]; then
      count='件数不明'
    else
      count="対象${count}件"
    fi
    printf '  未監査: (%s, %s]、%s\n' "$(utc "$((stamp - day))")" "$(utc "$stamp")" "$count"
  fi
done
printf '  区間=%d、監査済み=%d区間、未監査=%d区間\n' "$days" "$audited" "$((days - audited))"
printf '  omp schema v2 privacy違反（監査済み区間）\n'
printf '  本文: 形式=%d件、値=%d件\n' "$shape_count" "$value_count"
printf '  ラベル・構造化メタデータ: 形式=%d件、値=%d件\n' "$dimension_shape_count" "$dimension_value_count"
(( audited == days && shape_count + value_count + dimension_shape_count + dimension_value_count == 0 ))
