#!/usr/bin/env bash
set -euo pipefail

ruby -rjson -ryaml <<'RUBY'
dashboard_root = "grafana/provisioning/dashboards"
comparison_root = File.join(dashboard_root, "agent-comparison")
overview_path = File.join(comparison_root, "overview.json")
tokens_cache_path = File.join(comparison_root, "tokens-cache.json")
allowed_datasource_uids = %w[prometheus loki].freeze
allowed_loki_labels = %w[agent client event_kind tool_category success schema_version].freeze
high_cardinality_fields = %w[workspace model originator session_source].freeze
common_variables = %w[workspace agent client model originator session_source].freeze
claude_color = "#D97757"
codex_color = "#4C9BE8"

def assert_contract(condition, message)
  return if condition

  warn "NG: #{message}"
  exit 1
end

def dashboard_query(variable)
  query = variable["query"]
  query.is_a?(Hash) ? query["query"].to_s : query.to_s
end

def datasource_uid(datasource)
  case datasource
  when String
    datasource
  when Hash
    datasource["uid"]
  end
end

def walk(value, &block)
  yield value
  case value
  when Hash
    value.each_value { |child| walk(child, &block) }
  when Array
    value.each { |child| walk(child, &block) }
  end
end

def panel_expressions(panel)
  Array(panel["targets"]).filter_map { |target| target["expr"] }
end

def data_panels(dashboard)
  Array(dashboard["panels"]).reject { |panel| %w[row text].include?(panel["type"]) }
end

def has_fixed_color?(panel, matcher, color)
  Array(panel.dig("fieldConfig", "overrides")).any? do |override|
    next false unless override.dig("matcher", "id") == "byRegexp" && override.dig("matcher", "options") == matcher

    Array(override["properties"]).any? do |property|
      property["id"] == "color" &&
        property.dig("value", "mode") == "fixed" &&
        property.dig("value", "fixedColor") == color
    end
  end
end

def forbidden_amount_text?(text)
  text.match?(/cost|usd|価格|費用/i)
end

def has_agent_rename?(panel, source, replacement)
  Array(panel["transformations"]).any? do |transformation|
    transformation["id"] == "renameByRegex" &&
      transformation.dig("options", "regex") == "^#{source}(.*)$" &&
      transformation.dig("options", "renamePattern") == "#{replacement}$1"
  end
end

def has_agent_value_mapping?(panel, source, replacement, color)
  Array(panel.dig("fieldConfig", "overrides")).any? do |override|
    next false unless override.dig("matcher", "id") == "byName" && override.dig("matcher", "options") == "Agent"

    Array(override["properties"]).any? do |property|
      mapping = Array(property["value"]).find { |entry| entry["type"] == "value" } if property["id"] == "mappings"
      mapped_value = mapping&.dig("options", source)
      mapped_value&.fetch("text", nil) == replacement && mapped_value&.fetch("color", nil) == color
    end
  end
end

def has_session_percentiles?(panel)
  transformations = Array(panel["transformations"])
  series_to_rows = transformations.any? { |transformation| transformation["id"] == "seriesToRows" }
  group_by = transformations.find { |transformation| transformation["id"] == "groupBy" }
  fields = group_by&.dig("options", "fields") || {}
  metric_group = fields.dig("Metric", "operation") == "groupby"
  value_reducers = Array(fields.dig("Value", "aggregations"))

  series_to_rows && metric_group && %w[median p90].all? { |reducer| value_reducers.include?(reducer) }
end

def instant_full_range?(panel)
  targets = Array(panel["targets"])
  !targets.empty? && targets.all? do |target|
    expression = target["expr"].to_s
    range_windows = expression.scan(/\[([^\[\]]+)\]/).flatten
    target["queryType"] == "instant" && target["instant"] == true &&
      !range_windows.empty? && range_windows.all? { |window| window == "$__range" } &&
      !expression.include?("$__interval")
  end
end

def instant_fixed_window?(panel, window)
  targets = Array(panel["targets"])
  !targets.empty? && targets.all? do |target|
    expression = target["expr"].to_s
    range_windows = expression.scan(/\[([^\[\]]+)\]/).flatten
    target["queryType"] == "instant" && target["instant"] == true &&
      !range_windows.empty? && range_windows.all? { |range_window| range_window == window } &&
      !expression.include?("$__range") && !expression.include?("$__interval")
  end
end

def has_distinct_field_coverage?(query, fields, result_labels, event_labels)
  query.include?("unless on (#{result_labels})") &&
    query.include?("unless on (#{event_labels})") &&
    query.include?("sum by (#{event_labels})") && query.include?("count_over_time") &&
    fields.all? { |field| query.include?(%(#{field} != "")) }
end

assert_contract(File.file?(overview_path), "Agent Comparison overview がありません: #{overview_path}")
assert_contract(File.file?(tokens_cache_path), "token/cache dashboard がありません: #{tokens_cache_path}")

%w[failed_cost_total usage_USD_sum].each do |fixture|
  assert_contract(forbidden_amount_text?(fixture), "underscore区切りの金額語を検出できません: #{fixture}")
end

dashboard_files = Dir.glob(File.join(dashboard_root, "**", "*.json")).sort
assert_contract(!dashboard_files.empty?, "dashboard JSON がありません")

dashboards = dashboard_files.map do |path|
  begin
    [path, JSON.parse(File.read(path))]
  rescue JSON::ParserError => error
    warn "NG: JSONをparseできません: #{path}: #{error.message}"
    exit 1
  end
end

uids = dashboards.map { |path, dashboard| [path, dashboard["uid"].to_s] }
uids.each do |path, uid|
  assert_contract(!uid.empty?, "dashboard UID が空です: #{path}")
end
duplicate_uids = uids.group_by(&:last).select { |_uid, entries| entries.length > 1 }.keys
assert_contract(duplicate_uids.empty?, "dashboard UID が重複しています: #{duplicate_uids.join(', ')}")

dashboards.each do |path, dashboard|
  assert_contract(!dashboard["title"].to_s.strip.empty?, "dashboard title が空です: #{path}")
  assert_contract(dashboard["timezone"] == "browser", "timezone が browser ではありません: #{path}")
  assert_contract(
    dashboard["schemaVersion"].is_a?(Integer) && dashboard["schemaVersion"] >= 39,
    "Grafana 11向けschemaVersionではありません: #{path}"
  )

  walk(dashboard) do |value|
    next unless value.is_a?(Hash) && value.key?("datasource")

    datasource = value["datasource"]
    uid = datasource_uid(datasource)
    assert_contract(
      allowed_datasource_uids.include?(uid),
      "datasource UID が許可値ではありません: #{path}: #{datasource.inspect}"
    )
    next unless datasource.is_a?(Hash) && datasource.key?("type")

    assert_contract(
      datasource["type"] == uid,
      "datasource type と UID が一致しません: #{path}: #{datasource.inspect}"
    )
  end
end

comparison_dashboards = dashboards.select { |path, _dashboard| path.start_with?(comparison_root + File::SEPARATOR) }
assert_contract(!comparison_dashboards.empty?, "Agent Comparison dashboard がありません")

comparison_dashboards.each do |path, dashboard|
  variables = Array(dashboard.dig("templating", "list"))
  variables_by_name = variables.to_h { |variable| [variable["name"], variable] }
  missing_variables = common_variables - variables_by_name.keys
  assert_contract(missing_variables.empty?, "共通variableがありません: #{path}: #{missing_variables.join(', ')}")

  common_variables.each do |name|
    variable = variables_by_name.fetch(name)
    assert_contract(variable["type"] == "query", "#{name} variable がquery型ではありません: #{path}")
    assert_contract(variable["includeAll"] == true, "#{name} variable にAllがありません: #{path}")
    assert_contract(variable["allValue"] == ".*", "#{name} variable のAllが正規表現ではありません: #{path}")
    assert_contract(datasource_uid(variable["datasource"]) == "loki", "#{name} variable がLokiを参照していません: #{path}")
  end

  agent_query = dashboard_query(variables_by_name.fetch("agent"))
  client_query = dashboard_query(variables_by_name.fetch("client"))
  assert_contract(
    agent_query.match?(/label_values\(\{[^}]*schema_version="1"[^}]*\},\s*agent\)/),
    "agent variable がschema 1のlabel queryではありません: #{path}"
  )
  assert_contract(
    client_query.match?(/label_values\(\{[^}]*schema_version="1"[^}]*agent=~"\$agent"[^}]*\},\s*client\)/),
    "client variable がagent連動のlabel queryではありません: #{path}"
  )

  high_cardinality_fields.each do |field|
    variable = variables_by_name.fetch(field)
    query = dashboard_query(variable)
    assert_contract(query.start_with?("query_result("), "#{field} variable がquery resultではありません: #{path}")
    assert_contract(query.include?("sum by (#{field})"), "#{field} variable が値別集計ではありません: #{path}")
    assert_contract(query.include?("count_over_time("), "#{field} variable が期間内の実値を取得していません: #{path}")
    assert_contract(query.include?("| json"), "#{field} variable がJSON fieldを抽出していません: #{path}")
    assert_contract(query.include?("| #{field} != \"\""), "#{field} variable が空値を除外していません: #{path}")
    assert_contract(variable["regex"].to_s.include?("#{field}=\""), "#{field} variable に値抽出regexがありません: #{path}")
  end

  searchable_text = []
  walk(dashboard) do |value|
    next unless value.is_a?(Hash)

    %w[title description expr query].each do |key|
      text = value[key]
      searchable_text << text if text.is_a?(String)
    end
  end
  forbidden = searchable_text.select { |text| forbidden_amount_text?(text) }
  assert_contract(forbidden.empty?, "Agent Comparisonに金額query/title/descriptionがあります: #{path}")

  loki_queries = []
  variables.each do |variable|
    loki_queries << dashboard_query(variable) if datasource_uid(variable["datasource"]) == "loki"
  end
  Array(dashboard["panels"]).each do |panel|
    next unless datasource_uid(panel["datasource"]) == "loki"

    loki_queries.concat(panel_expressions(panel))
  end
  loki_queries.reject!(&:empty?)
  assert_contract(!loki_queries.empty?, "Loki query がありません: #{path}")

  loki_queries.each do |query|
    query_without_templates = query.gsub(/\{\{.*?\}\}/, "")
    selectors = query_without_templates.scan(/\{([^{}]*)\}/).flatten
    assert_contract(!selectors.empty?, "Loki query にstream selectorがありません: #{path}: #{query}")
    selectors.each do |selector|
      assert_contract(selector.include?('schema_version="1"'), "Loki query がschema_version=1を起点にしていません: #{path}: #{query}")
      labels = selector.scan(/([A-Za-z_][A-Za-z0-9_]*)\s*(?:!?=~?)/).flatten
      unexpected_labels = labels - allowed_loki_labels
      assert_contract(unexpected_labels.empty?, "Loki indexed selectorに高cardinality labelがあります: #{path}: #{unexpected_labels.join(', ')}")
    end

    high_cardinality_fields.each do |field|
      next unless query.include?("#{field}=~\"$#{field}\"")

      json_position = query.index("| json")
      filter_position = query.index("#{field}=~\"$#{field}\"")
      assert_contract(
        json_position && filter_position && filter_position > json_position,
        "#{field} filter がJSON抽出より前にあります: #{path}: #{query}"
      )
    end
  end
end

providers = YAML.safe_load_file(File.join(dashboard_root, "dashboards.yml")).fetch("providers")
comparison_provider = providers.find { |provider| provider["name"] == "agent-comparison" }
assert_contract(comparison_provider, "agent-comparison provider がありません")
assert_contract(comparison_provider["folder"] == "Agent Comparison", "Agent Comparison folder名が不正です")
assert_contract(comparison_provider["allowUiUpdates"] == false, "Agent ComparisonでUI更新が許可されています")
assert_contract(
  comparison_provider.dig("options", "path") == "/etc/grafana/provisioning/dashboards/agent-comparison",
  "Agent Comparisonのprovisioning pathが不正です"
)

overview = JSON.parse(File.read(overview_path))
assert_contract(overview["uid"] == "agent-comparison-overview", "overview UID が固定値ではありません")
overview_data_panels = data_panels(overview)
assert_contract(overview_data_panels.length >= 10, "overviewの比較panelが10枚未満です")

protocol_panel = Array(overview["panels"]).find { |panel| panel["type"] == "text" }
protocol_text = protocol_panel&.dig("options", "content").to_s
%w[品質 勝敗 欠損 30日].each do |term|
  assert_contract(protocol_text.include?(term), "比較プロトコルに#{term}の注意がありません")
end
assert_contract(protocol_text.match?(/0(?:として|扱い|に変換)/), "比較プロトコルに欠損を0扱いしない注意がありません")

row_titles = Array(overview["panels"]).select { |panel| panel["type"] == "row" }.map { |panel| panel["title"] }
required_rows = ["Coverage", "Token flow", "Behavior", "Latency"]
row_positions = required_rows.map { |title| row_titles.index(title) }
assert_contract(row_positions.none?(&:nil?) && row_positions == row_positions.sort, "比較rowの順序が不正です")

overview_data_panels.each do |panel|
  description = panel["description"].to_s
  assert_contract(description.include?("集計単位:"), "panel descriptionに集計単位がありません: #{panel['title']}")
  assert_contract(description.include?("重複"), "panel descriptionに重複排除の注意がありません: #{panel['title']}")
  assert_contract(description.include?("欠損"), "panel descriptionに欠損の注意がありません: #{panel['title']}")
  if panel["type"] == "table"
    assert_contract(has_agent_value_mapping?(panel, "claude_code", "Claude Code", claude_color), "Claudeのtable laneが統一されていません: #{panel['title']}")
    assert_contract(has_agent_value_mapping?(panel, "codex", "Codex", codex_color), "Codexのtable laneが統一されていません: #{panel['title']}")
  else
    assert_contract(has_fixed_color?(panel, "^Claude Code", claude_color), "Claudeの表示名/color matcherが統一されていません: #{panel['title']}")
    assert_contract(has_fixed_color?(panel, "^Codex", codex_color), "Codexの表示名/color matcherが統一されていません: #{panel['title']}")
    assert_contract(has_agent_rename?(panel, "claude_code", "Claude Code"), "Claude legend名が統一されていません: #{panel['title']}")
    assert_contract(has_agent_rename?(panel, "codex", "Codex"), "Codex legend名が統一されていません: #{panel['title']}")
  end

  panel_expressions(panel).each do |expression|
    assert_contract(expression.include?('agent=~"$agent"'), "agent filterがありません: #{panel['title']}")
    assert_contract(expression.include?('client=~"$client"'), "client filterがありません: #{panel['title']}")
    high_cardinality_fields.each do |field|
      assert_contract(expression.include?("#{field}=~\"$#{field}\""), "#{field} filterがありません: #{panel['title']}")
    end
  end
end

all_panel_expressions = overview_data_panels.flat_map { |panel| panel_expressions(panel) }

observed_session_panel = overview_data_panels.find { |panel| panel["title"] == "観測セッション" }
observed_session_query = panel_expressions(observed_session_panel || {}).join("\n")
assert_contract(observed_session_panel, "観測セッションpanelがありません")
assert_contract(observed_session_panel["description"].to_s.include?("期間内に観測されたsession"), "観測セッションの定義がdescriptionにありません")
assert_contract(
  observed_session_query.include?("session_id") && observed_session_query.include?("count by (agent)") &&
    observed_session_query.include?("sum by (agent, session_id)") && !observed_session_query.include?("event_kind="),
  "全正規化eventの非空session_idをdistinct集計していません"
)

client_panel = overview_data_panels.find { |panel| panel["title"] == "観測セッションのclient構成" }
client_query = panel_expressions(client_panel || {}).join("\n")
assert_contract(client_panel, "観測セッションのclient構成panelがありません")
assert_contract(
  client_query.include?("count by (agent, client)") && client_query.include?("sum by (agent, client, session_id)") &&
    !client_query.include?("event_kind="),
  "client構成が観測sessionをdistinct集計していません"
)
assert_contract(
  all_panel_expressions.any? { |query| query.include?('event_kind="token_usage"') && query.include?('usage_scope="model_response"') && query.include?("event_id") && query.include?("count_over_time") && query.include?("count by (agent)") },
  "model responseをevent_id単位で重複排除するpanelがありません"
)

%w[logical_input_tokens output_tokens cached_input_tokens].each do |field|
  assert_contract(
    all_panel_expressions.any? { |query| query.include?("unwrap #{field}") && query.match?(/max by \([^)]*event_id[^)]*\)/) && query.include?("max_over_time") },
    "#{field}をevent_id単位で重複排除するpanelがありません"
  )
end

assert_contract(
  all_panel_expressions.any? { |query| query.include?('event_kind="tool_activity"') && query.include?("tool_category") && query.include?("event_id") && query.include?("count by (agent, tool_category)") },
  "tool activityをevent_id単位で重複排除するpanelがありません"
)
assert_contract(
  all_panel_expressions.any? do |query|
    query.include?('success="false"') && query.include?('success=~"true|false"') &&
      query.include?("count by (agent)") && query.include?("/") && query.match?(/or\s+on\s*\(agent\)/) &&
      query.match?(/success=~"true\|false"[\s\S]*\*\s*0/)
  end,
  "successが存在するeventだけを分母にし、trueのみを0%にする失敗率panelがありません"
)
assert_contract(
  overview_data_panels.count { |panel| panel_expressions(panel).any? { |query| query.include?("session_id") } && has_session_percentiles?(panel) } >= 2,
  "sessionごとのmedian/p90を計算するpanelがありません"
)
assert_contract(
  all_panel_expressions.any? { |query| query.include?("unwrap duration_ms") && query.match?(/max by \([^)]*event_id[^)]*\)/) },
  "response時間をevent_id単位で重複排除するpanelがありません"
)
assert_contract(
  all_panel_expressions.none? { |query| query.match?(/\bor\s+vector\s*\(\s*0\s*\)/) },
  "欠損値を0へ変換するqueryがあります"
)
assert_contract(
  all_panel_expressions.none? { |query| query.include?("clamp_max") || query.match?(/\A\s*quantile\s+by/) },
  "Loki 3.3.2が解釈できないvector関数があります"
)

tokens_cache = JSON.parse(File.read(tokens_cache_path))
assert_contract(tokens_cache["uid"] == "agent-comparison-tokens-cache", "token/cache dashboard UID が固定値ではありません")

required_token_panel_titles = [
  "Logical Input Tokens",
  "Uncached Input Tokens",
  "Output Tokens",
  "Reasoning Output Tokens",
  "Cached Input Tokens",
  "Cache Read Ratio",
  "Cache利用応答率",
  "Warm Response Cache Read Ratio",
  "Cache Reuse Factor",
  "Reported / Derived Total差分",
  "セッション別中央値・p90"
].freeze
token_data_panels = data_panels(tokens_cache)
token_panels_by_title = token_data_panels.to_h { |panel| [panel["title"], panel] }
missing_token_panels = required_token_panel_titles - token_panels_by_title.keys
assert_contract(missing_token_panels.empty?, "token/cache必須panelがありません: #{missing_token_panels.join(', ')}")
assert_contract(token_data_panels.length == required_token_panel_titles.length, "token/cache data panelが11枚ではありません")

token_row_titles = Array(tokens_cache["panels"]).select { |panel| panel["type"] == "row" }.map { |panel| panel["title"] }
assert_contract(
  token_row_titles == ["Volume", "Cache efficiency", "Warm behavior", "Data quality"],
  "token/cache rowの順序が不正です: #{token_row_titles.join(' -> ')}"
)

token_data_panels.each do |panel|
  description = panel["description"].to_s
  %w[式: 分母: N/A: 重複排除:].each do |term|
    assert_contract(description.include?(term), "panel descriptionに#{term}がありません: #{panel['title']}")
  end

  if panel["type"] == "table"
    assert_contract(has_agent_value_mapping?(panel, "claude_code", "Claude Code", claude_color), "Claudeのtable laneが統一されていません: #{panel['title']}")
    assert_contract(has_agent_value_mapping?(panel, "codex", "Codex", codex_color), "Codexのtable laneが統一されていません: #{panel['title']}")
  else
    assert_contract(has_fixed_color?(panel, "^Claude Code", claude_color), "Claudeの表示名/color matcherが統一されていません: #{panel['title']}")
    assert_contract(has_fixed_color?(panel, "^Codex", codex_color), "Codexの表示名/color matcherが統一されていません: #{panel['title']}")
    assert_contract(has_agent_rename?(panel, "claude_code", "Claude Code"), "Claude legend名が統一されていません: #{panel['title']}")
    assert_contract(has_agent_rename?(panel, "codex", "Codex"), "Codex legend名が統一されていません: #{panel['title']}")
  end

  expressions = panel_expressions(panel)
  assert_contract(!expressions.empty?, "token/cache panelにqueryがありません: #{panel['title']}")
  expressions.each do |expression|
    assert_contract(expression.include?('event_kind="token_usage"'), "token_usage以外を比較するqueryがあります: #{panel['title']}")
    assert_contract(expression.include?('usage_scope="model_response"'), "model_response以外を混ぜるqueryがあります: #{panel['title']}")
    assert_contract(expression.include?('agent=~"$agent"'), "agent filterがありません: #{panel['title']}")
    assert_contract(expression.include?('client=~"$client"'), "client filterがありません: #{panel['title']}")
    high_cardinality_fields.each do |field|
      assert_contract(expression.include?("#{field}=~\"$#{field}\""), "#{field} filterがありません: #{panel['title']}")
    end
  end
end

token_expressions = token_data_panels.flat_map { |panel| panel_expressions(panel) }

selected_range_panel_titles = [
  "Logical Input Tokens",
  "Uncached Input Tokens",
  "Output Tokens",
  "Reasoning Output Tokens",
  "Cached Input Tokens",
  "Cache Read Ratio",
  "Cache利用応答率",
  "Cache Reuse Factor",
  "セッション別中央値・p90"
].freeze
selected_range_panel_titles.each do |title|
  panel = token_panels_by_title.fetch(title)
  assert_contract(
    instant_full_range?(panel),
    "選択期間全体を1回だけ評価するinstant queryではありません: #{panel['title']}"
  )
end

heavy_panel_titles = ["Warm Response Cache Read Ratio", "Reported / Derived Total差分"].freeze
heavy_panel_titles.each do |title|
  panel = token_panels_by_title.fetch(title)
  assert_contract(
    instant_fixed_window?(panel, "6h"),
    "選択期間末尾から固定6時間だけを評価するinstant queryではありません: #{title}"
  )
end

assert_contract(tokens_cache["refresh"] == false, "token/cache dashboardの自動refreshが無効ではありません")
assert_contract(tokens_cache.dig("time", "from") == "now-1h", "token/cache dashboardの既定期間が1時間ではありません")
assert_contract(
  tokens_cache.dig("timepicker", "refresh_intervals") == [] &&
    tokens_cache.dig("timepicker", "time_options") == %w[5m 15m 30m 1h 3h 6h],
  "token/cache dashboardに自動refresh intervalが残っています"
)

{
  "Logical Input Tokens" => "logical_input_tokens",
  "Uncached Input Tokens" => "uncached_input_tokens",
  "Output Tokens" => "output_tokens",
  "Reasoning Output Tokens" => "reasoning_output_tokens",
  "Cached Input Tokens" => "cached_input_tokens"
}.each do |title, field|
  query = panel_expressions(token_panels_by_title.fetch(title)).join("\n")
  assert_contract(
    query.include?("unwrap #{field}") && query.include?("max_over_time") &&
      query.match?(/max by \([^)]*event_id[^)]*\)/) && query.include?("sum by (agent)") &&
      has_distinct_field_coverage?(query, [field], "agent", "agent, event_id"),
    "#{title}がfield coverage確認後のevent_id重複排除・期間sumではありません"
  )
end

reasoning_panel = token_panels_by_title.fetch("Reasoning Output Tokens")
reasoning_description = reasoning_panel["description"].to_s
assert_contract(
  reasoning_description.include?("Claude") && reasoning_description.include?("非対応") && reasoning_description.include?("0") && reasoning_description.include?("bar"),
  "Claude reasoningをN/Aとして0 barを出さない説明がありません"
)
assert_contract(
  panel_expressions(reasoning_panel).none? { |query| query.match?(/\bor\s+(?:on\s*\([^)]*\)\s*)?.*\*\s*0/) },
  "reasoning欠損を0へ補うqueryがあります"
)

cache_read_query = panel_expressions(token_panels_by_title.fetch("Cache Read Ratio")).join("\n")
assert_contract(
  cache_read_query.include?("unwrap cached_input_tokens") && cache_read_query.include?("unwrap logical_input_tokens") &&
    cache_read_query.scan("sum by (agent)").length >= 2 && cache_read_query.include?("/") && cache_read_query.include?("> 0") &&
    !cache_read_query.match?(/\bavg(?:_|\s|\()/) &&
    has_distinct_field_coverage?(cache_read_query, %w[cached_input_tokens logical_input_tokens], "agent", "agent, event_id"),
  "Cache Read Ratioがcomplete field coverageを確認した期間sum同士または正の分母で計算されていません"
)

cache_utilization_query = panel_expressions(token_panels_by_title.fetch("Cache利用応答率")).join("\n")
assert_contract(
  cache_utilization_query.include?("unwrap cached_input_tokens") && cache_utilization_query.include?("> bool 0") &&
    cache_utilization_query.include?("count by (agent)") && cache_utilization_query.include?("sum by (agent)") &&
    cache_utilization_query.include?("/") &&
    has_distinct_field_coverage?(cache_utilization_query, ["cached_input_tokens"], "agent", "agent, event_id"),
  "Cache利用応答率がcached field coverageを確認したdistinct response比率ではありません"
)

cache_reuse_query = panel_expressions(token_panels_by_title.fetch("Cache Reuse Factor")).join("\n")
assert_contract(
  cache_reuse_query.include?("unwrap cached_input_tokens") && cache_reuse_query.include?("unwrap cache_write_input_tokens") &&
    cache_reuse_query.scan("sum by (agent)").length >= 2 && cache_reuse_query.include?("/") && cache_reuse_query.include?("> 0") &&
    !cache_reuse_query.match?(/\bavg(?:_|\s|\()/) &&
    has_distinct_field_coverage?(cache_reuse_query, %w[cached_input_tokens cache_write_input_tokens], "agent", "agent, event_id"),
  "Cache Reuse Factorがcomplete field coverageを確認した期間sum同士または正の分母で計算されていません"
)

warm_panel = token_panels_by_title.fetch("Warm Response Cache Read Ratio")
warm_query = panel_expressions(warm_panel).join("\n")
assert_contract(
  warm_query.include?("label_format entry_timestamp") && warm_query.include?("__timestamp__") &&
    warm_query.include?("unixEpochNanos") && warm_query.include?("min by (agent, session_id)") &&
    warm_query.include?("sum by (agent, session_id)") && warm_query.include?("count by (agent, session_id)") &&
    warm_query.include?("event_id") && warm_query.include?(" > 0") && warm_query.include?("/"),
  "warm responseがentry timestamp順の初回除外・event_id重複排除・1 response除外・正の分母で計算されていません"
)
assert_contract(
  !warm_query.include?("first_over_time") && warm_panel["description"].to_s.include?("entry timestamp") &&
    warm_panel["description"].to_s.include?("session_id欠損") && warm_panel["description"].to_s.include?("1件") &&
    warm_panel["description"].to_s.include?("分母0") && warm_panel["description"].to_s.include?("対象外"),
  "warm responseにpinned runtimeの時刻順と除外条件の説明がありません"
)
assert_contract(
  warm_query.include?("min by (agent, session_id, event_id) (min_over_time"),
  "warm responseが同じevent_idの最初のentry timestampを再送前から選べていません"
)
assert_contract(
  has_distinct_field_coverage?(
    warm_query,
    %w[cached_input_tokens logical_input_tokens],
    "agent",
    "agent, session_id, event_id"
  ),
  "warm responseが不完全sessionを含むagent seriesをN/Aへ抑止していません"
)
assert_contract(
  warm_query.scan(%(schema_version="1")).length <= 22,
  "warm response queryのstream scan数が22を超えています"
)
heavy_panel_titles.each do |title|
  description = token_panels_by_title.fetch(title)["description"].to_s
  assert_contract(
    description.include?("手動更新") && description.include?("選択期間末尾から直近6h"),
    "exact queryの手動更新・固定6時間窓の説明がありません: #{title}"
  )
end

quality_panel = token_panels_by_title.fetch("Reported / Derived Total差分")
quality_query = panel_expressions(quality_panel).join("\n")
assert_contract(
  quality_query.scan(%(schema_version="1")).length <= 21,
  "data quality queryのstream scan数が21を超えています"
)
assert_contract(
  quality_query.include?("reported_total_tokens") && quality_query.include?("derived_total_tokens") &&
    quality_query.include?("!= on (agent, event_id)") &&
    quality_query.include?('normalization_status="partial"') && quality_query.include?("event_id") &&
    quality_query.include?('session_id = ""') && quality_query.include?(" == 1") && quality_query.include?(" == 0") &&
    quality_query.include?(%(cached_input_tokens != "")) && quality_query.include?(%(logical_input_tokens != "")) &&
    quality_query.include?("unless on (agent, session_id, event_id)"),
  "reported/derived不一致・partial token event・cache field欠損・warm除外件数を明示するqueryがありません"
)

session_distribution_panel = token_panels_by_title.fetch("セッション別中央値・p90")
assert_contract(
  panel_expressions(session_distribution_panel).any? do |query|
    query.include?("sum by (agent, session_id)") && query.include?("event_id") &&
      has_distinct_field_coverage?(
        query,
        ["logical_input_tokens"],
        "agent, session_id",
        "agent, session_id, event_id"
      )
  end &&
    has_session_percentiles?(session_distribution_panel),
  "field coverage確認済みのsession別instant seriesからmedian/p90を算出していません"
)

assert_contract(
  token_expressions.none? { |query| query.include?("clamp_max") || query.match?(/\A\s*quantile\s+by/) },
  "token/cache dashboardにLoki 3.3.2非対応vector関数があります"
)
assert_contract(
  token_expressions.none? { |query| query.match?(/\bor\s+vector\s*\(\s*0\s*\)/) },
  "token/cache dashboardが欠損値をvector(0)へ変換しています"
)
assert_contract(
  token_expressions.none? { |query| query.include?("derived_total_tokens") && query.include?("reasoning_output_tokens") },
  "reasoning outputをderived totalへ再加算するqueryがあります"
)

puts "dashboard契約: OK (#{dashboards.length} dashboards, #{overview_data_panels.length} overview panels)"
RUBY
