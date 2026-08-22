#!/usr/bin/env bash
set -euo pipefail

ruby -rjson -ryaml <<'RUBY'
dashboard_root = "grafana/provisioning/dashboards"
comparison_root = File.join(dashboard_root, "agent-comparison")
overview_path = File.join(comparison_root, "overview.json")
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

assert_contract(File.file?(overview_path), "Agent Comparison overview がありません: #{overview_path}")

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
    selectors = query.scan(/\{([^{}]*)\}/).flatten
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

puts "dashboard契約: OK (#{dashboards.length} dashboards, #{overview_data_panels.length} overview panels)"
RUBY
