#!/usr/bin/env bash
set -euo pipefail

ruby -rjson -ryaml <<'RUBY'
dashboard_root = "grafana/provisioning/dashboards"
comparison_root = File.join(dashboard_root, "agent-comparison")
overview_path = File.join(comparison_root, "overview.json")
tokens_cache_path = File.join(comparison_root, "tokens-cache.json")
investigation_editing_path = File.join(comparison_root, "investigation-editing.json")
autonomy_reliability_path = File.join(comparison_root, "autonomy-reliability.json")
session_comparison_path = File.join(comparison_root, "session-comparison.json")
telemetry_health_path = File.join(comparison_root, "telemetry-health.json")
legacy_tools_path = File.join(dashboard_root, "json", "tools-activity.json")
allowed_datasource_uids = %w[prometheus loki loki-session loki-session-refresh].freeze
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

task9_preflight_failures = []
task9_preflight_failures << "session comparison dashboard がありません: #{session_comparison_path}" unless File.file?(session_comparison_path)
task9_preflight_failures << "Telemetry Health dashboard がありません: #{telemetry_health_path}" unless File.file?(telemetry_health_path)

begin
  legacy_tools = JSON.parse(File.read(legacy_tools_path))
  legacy_loki_panels = data_panels(legacy_tools).select { |panel| datasource_uid(panel["datasource"]) == "loki" }
  unless !legacy_loki_panels.empty? && legacy_loki_panels.all? { |panel|
    expressions = panel_expressions(panel)
    expressions.any? { |expression| !expression.include?('schema_version="1"') } &&
      expressions.any? { |expression| expression.include?('schema_version="1"') }
  }
    task9_preflight_failures << "Tools & Activity の全Loki panelが旧・新schema targetを併記していません"
  end
rescue JSON::ParserError => error
  task9_preflight_failures << "Tools & Activityをparseできません: #{error.message}"
end

unless task9_preflight_failures.empty?
  task9_preflight_failures.each { |failure| warn "NG: #{failure}" }
  exit 1
end

assert_contract(File.file?(overview_path), "Agent Comparison overview がありません: #{overview_path}")
assert_contract(File.file?(tokens_cache_path), "token/cache dashboard がありません: #{tokens_cache_path}")
assert_contract(
  File.file?(investigation_editing_path),
  "調査・編集dashboard がありません: #{investigation_editing_path}"
)
assert_contract(
  File.file?(autonomy_reliability_path),
  "自律性・安定性dashboard がありません: #{autonomy_reliability_path}"
)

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
      datasource["type"] == (uid.start_with?("loki-session") ? "loki" : uid),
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
    assert_contract(%w[loki loki-session].include?(datasource_uid(variable["datasource"])), "#{name} variable がLokiを参照していません: #{path}")
  end

  agent_query = dashboard_query(variables_by_name.fetch("agent"))
  client_query = dashboard_query(variables_by_name.fetch("client"))
  session_view = [tokens_cache_path, investigation_editing_path, autonomy_reliability_path].include?(path)
  session_schema = session_view ? /schema_version(?:="1"|=~"1\|2")/ : /schema_version="1"/
  assert_contract(
    agent_query.match?(/label_values\(\{[^}]*#{session_schema}[^}]*\},\s*agent\)/),
    "agent variable がschema 1のlabel queryではありません: #{path}"
  )
  assert_contract(
    client_query.match?(/label_values\(\{[^}]*#{session_schema}[^}]*agent=~"\$agent"[^}]*\},\s*client\)/),
    "client variable がagent連動のlabel queryではありません: #{path}"
  )

  high_cardinality_fields.each do |field|
    variable = variables_by_name.fetch(field)
    query = dashboard_query(variable)
    if datasource_uid(variable["datasource"]) == "loki-session"
      kind = case path
             when tokens_cache_path then "token_usage"
             when autonomy_reliability_path then "autonomy"
             else "tool_activity"
             end
      expected = %(label_values({llm_dashboard_options="#{kind}", agent="${agent:percentencode}", client="${client:percentencode}", workspace="${workspace:percentencode}"}, #{field}))
      assert_contract(query == expected, "#{field} variable がagent/client/workspaceに応じた候補を参照していません: #{path}")
      next
    end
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
    loki_queries << dashboard_query(variable) if %w[loki loki-session].include?(datasource_uid(variable["datasource"]))
  end
  Array(dashboard["panels"]).each do |panel|
    next unless %w[loki loki-session].include?(datasource_uid(panel["datasource"]))

    loki_queries.concat(panel_expressions(panel))
  end
  loki_queries.reject!(&:empty?)
  assert_contract(!loki_queries.empty?, "Loki query がありません: #{path}")

  loki_queries.each do |query|
    query_without_templates = query.gsub(/\{\{.*?\}\}/, "").gsub(/\$\{[^{}]+\}/, "")
    selectors = query_without_templates.scan(/\{([^{}]*)\}/).flatten
    assert_contract(!selectors.empty?, "Loki query にstream selectorがありません: #{path}: #{query}")
    selectors.each do |selector|
      next if selector.match?(/\Allm_dashboard_view="[a-z_]+"\z/)
      next if selector.match?(/\Allm_dashboard_options="(?:token_usage|tool_activity|autonomy)", agent="", client="", workspace=""\z/)
      schema_ok = selector.match?(session_schema) || (session_view && selector.include?('schema_version="2"'))
      assert_contract(schema_ok, "Loki query が承認されたスキーマを起点にしていません: #{path}: #{query}")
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
  token_row_titles == ["Volume", "Cache efficiency", "Warm behavior", "Data quality", "セッションの入力を見直す"],
  "token/cache rowの順序が不正です: #{token_row_titles.join(' -> ')}"
)

session_row = tokens_cache.fetch("panels").find { |panel| panel["title"] == "セッションの入力を見直す" }
assert_contract(session_row["collapsed"] && session_row.fetch("panels").map { |panel| panel["type"] } == %w[table barchart table table], "セッション行が標準の折りたたみ棒・表ではありません")
snapshot = tokens_cache.dig("templating", "list").find { |variable| variable["name"] == "llmd_snapshot" }
assert_contract(
  snapshot && snapshot["skipUrlSync"] && datasource_uid(snapshot["datasource"]) == "loki-session-refresh" &&
    session_row.fetch("panels").all? { |panel| panel_expressions(panel).any? { |query| query.include?('${llmd_snapshot:raw}') } },
  "セッション行の各パネルが同じ更新の観測結果を参照していません"
)
session_bar = session_row.fetch("panels")[1]
session_table = session_row.fetch("panels").find { |panel| panel["title"] == "期間内のセッション" }
session_counts = session_row.fetch("panels").find { |panel| panel["title"] == "対象と集計の状態" }
session_box = tokens_cache.dig("templating", "list").find { |variable| variable["name"] == "session" }
assert_contract(session_box && session_box["type"] == "textbox" && session_box["hide"].to_i.zero?,
                "セッション条件を上部の入力欄で確認・解除できません")
count_fields = session_counts.fetch("transformations").find { |step| step["id"] == "organize" }.dig("options", "renameByName")
assert_contract(
  %w[bar_summary table_summary session_filter].all? { |field| count_fields.key?(field) } &&
    session_counts.fetch("description").include?("棒：表示N／順位対象M、内訳欠損K、順位対象外（キー未確認）J。表：対象T"),
  "棒・表の件数の内訳と適用中のセッション条件がありません"
)
source_column = session_table.fetch("transformations").find { |step| step["id"] == "organize" }.fetch("options")
assert_contract(
  source_column.dig("renameByName", "source_display") == "観測元" && !source_column.dig("excludeByName", "source_display"),
  "セッション表に観測元の短縮表示がありません"
)
model_table = session_row.fetch("panels").find { |panel| panel["title"] == "提供元・モデル別の応答" }
assert_contract(
  model_table && panel_expressions(model_table).any? { |query| query.include?('llm_dashboard_view="session_models"') && query.include?('${session:percentencode}') },
  "個別セッションのモデル別内訳がありません"
)
assert_contract(session_bar.dig("options", "orientation") == "horizontal" && session_bar.dig("options", "stacking") == "normal", "入力の内訳は横向きの通常の積み上げ棒で表示します")
assert_contract(tokens_cache.dig("time", "from") == "now-1h" && overview.fetch("links").any? { |link| link["url"].include?("from=now-6h") }, "既定の1時間と専用の6時間リンクが必要です")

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

investigation = JSON.parse(File.read(investigation_editing_path))
assert_contract(
  investigation["uid"] == "agent-comparison-investigation-editing",
  "調査・編集dashboard UIDが固定値ではありません"
)
required_investigation_titles = [
  "Reference Events",
  "Unique Files Lower Bound",
  "Reference Coverage Ratio",
  "Reread Count / Ratio",
  "Search Events",
  "Write Events",
  "External Reference Events",
  "Exact / Heuristic",
  "参照ファイル一覧",
  "検索pattern一覧",
  "最初の編集までの時間",
  "ツール実行順序",
  "ツール失敗率と成否不明",
  "最初と最後の観測時刻"
].freeze
investigation_data_panels = data_panels(investigation)
investigation_panels_by_title = investigation_data_panels.to_h { |panel| [panel["title"], panel] }
missing_investigation_panels = required_investigation_titles - investigation_panels_by_title.keys
assert_contract(
  missing_investigation_panels.empty?,
  "調査・編集必須panelがありません: #{missing_investigation_panels.join(', ')}"
)
assert_contract(
  investigation_data_panels.length == required_investigation_titles.length,
  "調査・編集行動の必須パネル数が一致しません"
)

investigation_data_panels.each do |panel|
  description = panel["description"].to_s
  %w[式: 分母: N/A: 重複排除:].each do |term|
    assert_contract(description.include?(term), "調査・編集descriptionに#{term}がありません: #{panel['title']}")
  end
  assert_contract(panel.dig("fieldConfig", "defaults", "noValue") == "N/A", "欠損表示がN/Aではありません: #{panel['title']}")
end

reference_titles = [
  "Unique Files Lower Bound", "External Reference Events", "Exact / Heuristic", "参照ファイル一覧"
].freeze
reference_expressions = reference_titles.flat_map do |title|
  panel_expressions(investigation_panels_by_title.fetch(title)).reject { |query| query.include?('llm_dashboard_view="tool_unique_support"') }
end
assert_contract(
  reference_expressions.all? { |query| query.include?('operation=~"read|search"') && query.include?("event_id") },
  "reference queryがread/search限定またはevent_id重複排除ではありません"
)
assert_contract(
  reference_expressions.none? { |query| query.include?('operation="write"') || query.include?('operation=~"read|search|write"') },
  "reference queryへwriteが混入しています"
)

unique_panel = investigation_panels_by_title.fetch("Unique Files Lower Bound")
unique_query = panel_expressions(unique_panel).join("\n")
assert_contract(
  unique_panel["description"].to_s.include?("file_path") && unique_panel["description"].to_s.include?("Lower Bound") &&
    unique_query.include?("session_id, file_path") && unique_query.include?('file_path != ""'),
  "Unique Files Lower Boundがdistinct session/file_pathの下限ではありません"
)

session_variables = investigation.dig("templating", "list").map { |variable| variable["name"] }
assert_contract(%w[session source provider].all? { |name| session_variables.include?(name) }, "リンク先にセッション・観測元・提供元の変数がありません")
%w[Reference\ Events Reference\ Coverage\ Ratio Reread\ Count\ /\ Ratio ツール実行順序 ツール失敗率と成否不明].each do |title|
  assert_contract(panel_expressions(investigation_panels_by_title.fetch(title)).all? { |query|
    query.include?('${session:percentencode}') && query.include?('${source:percentencode}')
  }, "セッションと観測元で絞れない行動パネルがあります: #{title}")
end
assert_contract(session_table.to_json.include?("action_url"), "セッションの表から行動に移るリンクがありません")

reference_table = investigation_panels_by_title.fetch("参照ファイル一覧")
reference_table_text = reference_table.to_json
%w[agent session_id file_path operation reference_confidence detection_source].each do |field|
  assert_contract(reference_table_text.include?(field), "参照一覧に#{field}がありません")
end
assert_contract(
  !reference_table_text.match?(%r{/(Users|home)/|[A-Za-z]:\\\\Users\\\\}),
  "参照一覧fixtureへabsolute pathが埋め込まれています"
)

pattern_table = investigation_panels_by_title.fetch("検索pattern一覧")
assert_contract(
  pattern_table.to_json.include?("search_pattern") && panel_expressions(pattern_table).all? { |query| query.include?('search_pattern != ""') },
  "検索pattern一覧が正規化済みsearch_patternだけを表示していません"
)

first_edit_panel = investigation_panels_by_title.fetch("最初の編集までの時間")
first_edit_query = panel_expressions(first_edit_panel).join("\n")
assert_contract(
  first_edit_query.include?('operation="write"') && first_edit_query.include?("claude_code.session_start") &&
    first_edit_query.include?("codex.conversation_starts") && first_edit_query.include?("min by (agent, session_id, event_id)") &&
    first_edit_query.scan("event_timestamp > 0").length == 2 && first_edit_query.include?("unwrap event_timestamp") &&
    first_edit_query.include?("/ 1000000000"),
  "first editが実session startから最初のwriteまでをsecondsで算出していません"
)
assert_contract(
  first_edit_panel["description"].to_s.include?("開始event欠損") &&
    first_edit_panel["description"].to_s.include?("現行catalog") && first_edit_panel["description"].to_s.include?("N/A"),
  "first editにClaude session_startのversion/availabilityまたはN/A説明がありません"
)

timeline_panel = investigation_panels_by_title.fetch("ツール実行順序")
timeline_text = timeline_panel.to_json
%w[time operation detection outcome].each do |field|
  assert_contract(timeline_text.include?(field), "timelineにsafe field #{field}がありません")
end
%w[raw_args raw_output arguments command patch prompt tool_output].each do |field|
  assert_contract(!timeline_text.match?(/\b#{Regexp.escape(field)}\b/i), "timelineに禁止field #{field}があります")
end

autonomy = JSON.parse(File.read(autonomy_reliability_path))
assert_contract(
  autonomy["uid"] == "agent-comparison-autonomy-reliability",
  "自律性・安定性dashboard UIDが固定値ではありません"
)
required_autonomy_titles = [
  "Approval要求・承認・拒否",
  "API失敗率",
  "ツール失敗率",
  "再試行",
  "Context Compaction",
  "Skill利用",
  "MCP利用",
  "Subagent利用",
  "TTFT / TTFM / Turn Duration",
  "比較条件の注意"
].freeze
autonomy_panels = Array(autonomy["panels"])
autonomy_panels_by_title = autonomy_panels.to_h { |panel| [panel["title"], panel] }
missing_autonomy_panels = required_autonomy_titles - autonomy_panels_by_title.keys
assert_contract(missing_autonomy_panels.empty?, "自律性・安定性必須panelがありません: #{missing_autonomy_panels.join(', ')}")

autonomy_variables = Array(autonomy.dig("templating", "list")).to_h { |variable| [variable["name"], variable] }
%w[approval_policy sandbox_policy].each do |name|
  variable = autonomy_variables[name]
  assert_contract(variable, "#{name} variableがありません")
  assert_contract(variable["includeAll"] == true && variable["allValue"] == ".*", "#{name} variableのAll契約が不正です")
  query = dashboard_query(variable)
  assert_contract(query.include?("| json") && query.include?("#{name} != \"\""), "#{name} variableがsafe JSON fieldを参照していません")
end

autonomy_data_panels = data_panels(autonomy)
autonomy_data_panels.each do |panel|
  description = panel["description"].to_s
  %w[式: 分母: N/A: 境界:].each do |term|
    assert_contract(description.include?(term), "自律性・安定性descriptionに#{term}がありません: #{panel['title']}")
  end
  assert_contract(panel.dig("fieldConfig", "defaults", "noValue") == "N/A", "欠損表示がN/Aではありません: #{panel['title']}")
end

approval_panel = autonomy_panels_by_title.fetch("Approval要求・承認・拒否")
approval_query = panel_expressions(approval_panel).join("\n")
assert_contract(
  approval_query.include?('event_kind="approval"') && approval_query.include?("approval_policy") &&
    approval_query.include?("sandbox_policy") && approval_query.include?("approval_decision") &&
    approval_query.include?("approved_with_amendment") && approval_query.include?("approved_for_session") &&
    approval_query.include?("accept") && approval_query.include?("denied") && approval_query.include?("reject") &&
    approval_query.include?("abort") && approval_query.include?("event_id"),
  "approval queryがclosed decisionの共通表示・condition・重複排除を満たしていません"
)

api_failure_panel = autonomy_panels_by_title.fetch("API失敗率")
api_failure_query = panel_expressions(api_failure_panel).join("\n")
assert_contract(
  api_failure_query.include?("claude_code.api_error") && api_failure_query.include?("codex.api_request") &&
    api_failure_query.include?('success="false"') && api_failure_query.include?('success=~"true|false"') &&
    api_failure_query.include?("/") && api_failure_query.include?("event_id") &&
    api_failure_panel["description"].to_s.include?("success欠損"),
  "API失敗率が観測済みsuccessだけを分母にしていません"
)

tool_failure_panel = autonomy_panels_by_title.fetch("ツール失敗率")
assert_contract(
  datasource_uid(tool_failure_panel["datasource"]) == "loki-session" &&
    panel_expressions(tool_failure_panel).any? { |expr| expr.include?('llm_dashboard_view="tool_failure"') },
  "ツール失敗率がセッション画面と同じ完了イベント集計を使っていません"
)

retry_panel = autonomy_panels_by_title.fetch("再試行")
retry_query = panel_expressions(retry_panel).join("\n")
assert_contract(
  retry_query.include?("unwrap attempt") && retry_query.include?("- count by (agent)") && retry_query.include?("unless on (agent)") &&
    retry_query.include?("claude_code.api_error") && retry_query.include?("codex.api_request") &&
    retry_panel["description"].to_s.include?("attempt - 1") && retry_panel["description"].to_s.include?("1..100"),
  "再試行がattempt-1・field coverage・provider別境界を満たしていません"
)

%w[Skill利用 MCP利用 Subagent利用].zip(%w[skill mcp subagent]).each do |title, category|
  panel = autonomy_panels_by_title.fetch(title)
  query = panel_expressions(panel).join("\n")
  assert_contract(
    query.include?('event_kind="tool_activity"') && query.include?(%(tool_category="#{category}")) && query.include?("event_id"),
    "#{title}が共通tool_activityのdistinct eventではありません"
  )
end

compaction_panel = autonomy_panels_by_title.fetch("Context Compaction")
assert_contract(
  panel_expressions(compaction_panel).join("\n").include?("claude_code.compaction") &&
    compaction_panel["description"].to_s.include?("Claude Code event"),
  "Claude Context Compactionのsource event境界がありません"
)
codex_compaction_panel = autonomy_panels_by_title["Context Compaction — Codex native"]
assert_contract(codex_compaction_panel, "Codex native compaction panelがありません")
assert_contract(
  panel_expressions(codex_compaction_panel).join("\n").include?("codex_task_compact_total"),
  "Codex compactionがpinned Collector実名ではありません"
)

latency_panel = autonomy_panels_by_title.fetch("TTFT / TTFM / Turn Duration")
latency_query = panel_expressions(latency_panel).join("\n")
%w[
  codex_turn_ttft_duration_ms_milliseconds_sum
  codex_turn_ttft_duration_ms_milliseconds_count
  codex_turn_ttfm_duration_ms_milliseconds_sum
  codex_turn_ttfm_duration_ms_milliseconds_count
  codex_turn_e2e_duration_ms_milliseconds_sum
  codex_turn_e2e_duration_ms_milliseconds_count
].each do |metric_name|
  assert_contract(latency_query.include?(metric_name), "latencyにpinned Collector metric #{metric_name}がありません")
end
assert_contract(
  latency_query.scan(%r{/\s*1000}).length == 3 && latency_panel.dig("fieldConfig", "defaults", "unit") == "s" &&
    latency_panel["description"].to_s.include?("Claude Code") && latency_panel["description"].to_s.include?("active_time.total") &&
    latency_panel["description"].to_s.include?("N/A"),
  "latencyのmilliseconds→seconds変換またはClaude非対応境界が不正です"
)

behavior_expressions = (investigation_data_panels + autonomy_data_panels).flat_map { |panel| panel_expressions(panel) }
assert_contract(
  behavior_expressions.none? { |query| query.match?(/\bor\s+vector\s*\(\s*0\s*\)/) },
  "調査・自律性dashboardが欠損をvector(0)へ変換しています"
)

fix_round_1_failures = []

[investigation, autonomy].each do |dashboard|
  guarded_timepicker = dashboard.dig("timepicker", "refresh_intervals") == [] &&
    dashboard.dig("timepicker", "time_options") == %w[5m 15m 30m 1h 3h 6h]
  fix_round_1_failures << "#{dashboard['title']}にbounded timepicker guardがありません" unless guarded_timepicker
end

timeline_sort = Array(timeline_panel["transformations"]).find { |transformation| transformation["id"] == "sortBy" }
timeline_is_datetime = timeline_panel.dig("fieldConfig", "overrides").any? do |override|
  override.dig("matcher", "options") == "時刻" &&
    override.fetch("properties").any? { |property| property["id"] == "unit" && property["value"] == "dateTimeAsIso" }
end
timeline_is_ascending = Array(timeline_sort&.dig("options", "sort")).any? do |sort|
  sort["field"] == "order" && sort["desc"] != true
end
unless timeline_is_datetime && timeline_is_ascending
  fix_round_1_failures << "timelineにevent timestampの日時unitまたは昇順sortByがありません"
end

native_filter_terms = %w[workspace model originator session_source]
native_panels = autonomy_data_panels.select { |panel| datasource_uid(panel["datasource"]) == "prometheus" }
native_notice = autonomy_panels_by_title.fetch("比較条件の注意").dig("options", "content").to_s
unless native_filter_terms.all? { |term| native_notice.include?(term) } && native_notice.include?("適用されません")
  fix_round_1_failures << "先頭説明にnative panelへ非適用の4 filterが明示されていません"
end
native_panels.each do |panel|
  description = panel["description"].to_s
  unless native_filter_terms.all? { |term| description.include?(term) } && description.include?("適用されません")
    fix_round_1_failures << "native panelに非適用の4 filterが明示されていません: #{panel['title']}"
  end
end

unless panel_expressions(pattern_table).all? { |query| query.include?('search_pattern != "[REDACTED]"') }
  fix_round_1_failures << "検索pattern一覧が[REDACTED]を除外していません"
end

unless panel_expressions(approval_panel).all? do |query|
  query.include?('approval_policy != ""') && query.include?('sandbox_policy != ""')
end
  fix_round_1_failures << "approval queryがpolicy/sandbox欠損eventを除外していません"
end

api_targets = Array(api_failure_panel["targets"]).to_h { |target| [target["refId"], target["expr"].to_s] }
claude_api_query = api_targets["A"].to_s
codex_api_query = api_targets["B"].to_s
unless api_targets.keys.sort == %w[A B] &&
       claude_api_query.include?('agent="claude_code"') &&
       claude_api_query.include?("claude_code.api_error") &&
       claude_api_query.include?("claude_code.api_request") &&
       !claude_api_query.include?("success=") &&
       codex_api_query.include?('agent="codex"') &&
       codex_api_query.include?('success="false"') &&
       codex_api_query.include?('success=~"true|false"')
  fix_round_1_failures << "API失敗率がClaude event境界とCodex success境界の別seriesではありません"
end

unless fix_round_1_failures.empty?
  fix_round_1_failures.each { |failure| warn "NG: #{failure}" }
  exit 1
end

session_comparison = JSON.parse(File.read(session_comparison_path))
assert_contract(
  session_comparison["uid"] == "agent-comparison-session-comparison",
  "session comparison UIDが固定値ではありません"
)
assert_contract(session_comparison["refresh"] == false, "session comparisonの自動refreshが無効ではありません")
assert_contract(
  session_comparison.dig("time", "from") == "now-1h" &&
    session_comparison.dig("timepicker", "refresh_intervals") == [] &&
    session_comparison.dig("timepicker", "time_options") == %w[5m 15m 30m 1h 3h 6h],
  "session comparisonが最大6時間のbounded timepickerではありません"
)

session_variables = Array(session_comparison.dig("templating", "list")).to_h { |variable| [variable["name"], variable] }
task9_fix_1_failures = []
task9_fix_2_failures = []
{
  "claude_session_id" => "claude_code",
  "codex_session_id" => "codex"
}.each do |name, agent|
  variable = session_variables[name]
  assert_contract(variable, "#{name} variableがありません")
  assert_contract(variable["type"] == "query" && variable["multi"] == false && variable["includeAll"] == false, "#{name}が単一query選択ではありません")
  query = dashboard_query(variable)
  assert_contract(query.start_with?("query_result("), "#{name}が期間内候補を返すquery_resultではありません")
  assert_contract(query.include?(%(schema_version="1",agent="#{agent}")), "#{name}がagentを#{agent}へ固定していません")
  assert_contract(query.include?("sum by (session_id)") && query.include?("count_over_time"), "#{name}がsession候補を実eventから集計していません")
  assert_contract(query.include?("| json") && query.include?('session_id != ""'), "#{name}がJSON本文の非空session_idを参照していません")
  %w[client workspace model].each do |field|
    assert_contract(query.include?(%(#{field}=~"$#{field}")), "#{name}が#{field}で候補を絞っていません")
  end
  assert_contract(variable["regex"].to_s.include?('session_id="'), "#{name}にopaque session ID抽出regexがありません")
end

{
  "claude_session_fallback" => "Claude Code",
  "codex_session_fallback" => "Codex"
}.each do |name, lane|
  variable = session_variables[name]
  assert_contract(variable && variable["type"] == "textbox", "#{name} textbox fallbackがありません")
  fallback_text = [variable["label"], variable["description"]].compact.join(" ")
  assert_contract(
    fallback_text.include?(lane) && fallback_text.include?("保存済みsession ID"),
    "#{name}に入力するopaque IDの境界説明がありません"
  )
  unless fallback_text.include?("候補") && fallback_text.include?("空") && fallback_text.include?("優先")
    task9_fix_1_failures << "#{name}に候補優先/fallback発動条件の説明がありません"
  end
  unless fallback_text.include?("両方") && fallback_text.include?("N/A")
    task9_fix_2_failures << "#{name}に候補/fallback両方空=N/Aの説明がありません"
  end
end

required_session_titles = [
  "Session context",
  "Model responses",
  "Response duration",
  "Logical input tokens",
  "Output tokens",
  "Reasoning output tokens",
  "Cached input tokens",
  "Uncached input tokens",
  "Reference events",
  "Search events",
  "Write events",
  "Test events",
  "Tool categories",
  "Tool timeline",
  "Failures",
  "Retries",
  "Approvals"
].freeze
session_data_panels = data_panels(session_comparison)
session_panels_by_title = session_data_panels.to_h { |panel| [panel["title"], panel] }
missing_session_panels = required_session_titles - session_panels_by_title.keys
assert_contract(missing_session_panels.empty?, "session comparison必須panelがありません: #{missing_session_panels.join(', ')}")

session_row_titles = Array(session_comparison["panels"]).select { |panel| panel["type"] == "row" }.map { |panel| panel["title"] }
assert_contract(
  session_row_titles == ["Context", "Response & tokens", "Work pattern", "Reliability"],
  "session comparisonの情報階層が不正です: #{session_row_titles.join(' -> ')}"
)

session_data_panels.each do |panel|
  targets = Array(panel["targets"])
  assert_contract(targets.map { |target| target["refId"] }.sort == %w[A B], "左右2 targetではありません: #{panel['title']}")
  assert_contract(panel.dig("fieldConfig", "defaults", "noValue") == "N/A", "欠損表示がN/Aではありません: #{panel['title']}")
  description = panel["description"].to_s
  %w[N/A 境界: 重複排除:].each do |term|
    assert_contract(description.include?(term), "session comparison descriptionに#{term}がありません: #{panel['title']}")
  end
  assert_contract(has_fixed_color?(panel, "^Claude Code", claude_color), "Claude左lane色が不正です: #{panel['title']}")
  assert_contract(has_fixed_color?(panel, "^Codex", codex_color), "Codex右lane色が不正です: #{panel['title']}")

  {"A" => ["claude_code", "claude_session_id", "claude_session_fallback", "codex"],
   "B" => ["codex", "codex_session_id", "codex_session_fallback", "claude_code"]}.each do |ref_id, contract|
    agent, session_name, fallback_name, forbidden_agent = contract
    target = targets.find { |candidate| candidate["refId"] == ref_id }
    expression = target["expr"].to_s
    session_reference = expression.match?(/\$(?:\{#{Regexp.escape(session_name)}(?::[^}]*)?\}|#{Regexp.escape(session_name)})/)
    fallback_reference = expression.match?(/\$(?:\{#{Regexp.escape(fallback_name)}(?::[^}]*)?\}|#{Regexp.escape(fallback_name)})/)
    assert_contract(expression.include?(%(agent="#{agent}")), "#{ref_id} targetが#{agent}へ固定されていません: #{panel['title']}")
    assert_contract(session_reference && fallback_reference, "#{ref_id} targetが選択session/fallbackへ限定されていません: #{panel['title']}")
    assert_contract(!expression.include?(%(agent="#{forbidden_agent}")), "#{ref_id} targetへ反対laneが混入しています: #{panel['title']}")
    assert_contract(target["legendFormat"].to_s.start_with?(ref_id == "A" ? "Claude Code" : "Codex"), "左右laneのlegendが不正です: #{panel['title']}")
    if expression.include?(%(\${#{session_name}:regex}|\${#{fallback_name}:regex})) ||
       !expression.include?(%(session_id=~"\${#{session_name}:regex}")) ||
       !expression.include?(%(session_id=~"\${#{fallback_name}:regex}")) ||
       !expression.include?(%(session_candidate_gate=~"\${#{session_name}:regex}")) ||
       !expression.include?(%(session_candidate_gate!~"\${#{session_name}:regex}")) ||
       !expression.match?(/\)\s+or\s+\(/)
      task9_fix_1_failures << "#{ref_id} targetが候補優先の単一effective session選択ではありません: #{panel['title']}"
    end
    unless expression.include?(%(session_candidate_gate!~"\${#{fallback_name}:regex}"))
      task9_fix_2_failures << "#{ref_id} targetがfallback非空時だけ有効ではありません: #{panel['title']}"
    end
    if expression.match?(/\$\{(?:#{Regexp.escape(session_name)}|#{Regexp.escape(fallback_name)}):(?!regex\})/)
      task9_fix_1_failures << "#{ref_id} targetがsession IDをregex escapeせず挿入しています: #{panel['title']}"
    end
  end
end

duration_description = session_panels_by_title.fetch("Response duration")["description"].to_s
unless %w[Claude\ Code Codex api_request response.completed].all? { |term| duration_description.include?(term) }
  task9_fix_1_failures << "Response durationにprovider別source/event観測境界がありません"
end
approval_description = session_panels_by_title.fetch("Approvals")["description"].to_s
unless %w[Claude\ Code Codex tool_decision].all? { |term| approval_description.include?(term) } &&
       approval_description.include?("approval_request")
  task9_fix_1_failures << "Approvalsにprovider別source/event観測境界がありません"
end

session_searchable_text = []
walk(session_comparison) do |value|
  next unless value.is_a?(Hash)
  %w[title description expr query content].each do |key|
    session_searchable_text << value[key] if value[key].is_a?(String)
  end
end
assert_contract(
  session_searchable_text.none? { |value| value.match?(/\b(?:winner|score)\b|勝者|自動順位/i) },
  "session comparisonに自動勝敗評価があります"
)
assert_contract(session_searchable_text.none? { |value| forbidden_amount_text?(value) }, "session comparisonに金額表示があります")

count_or_ratio_titles = [
  "Model responses", "Reference events", "Search events", "Write events", "Test events",
  "Tool categories", "Failures", "Approvals"
].freeze
count_or_ratio_titles.each do |title|
  panel_expressions(session_panels_by_title.fetch(title)).each do |expression|
    assert_contract(
      expression.include?("event_id") && expression.include?("count_over_time") && expression.include?("sum by"),
      "count/ratioがevent_idで重複排除されていません: #{title}"
    )
  end
end

panel_expressions(session_panels_by_title.fetch("Retries")).each do |expression|
  assert_contract(
    expression.include?("event_id") && expression.include?("max_over_time") &&
      expression.include?("unwrap attempt") && expression.include?("- 1"),
    "retryがevent_idごとのattempt - 1ではありません"
  )
end

telemetry_health = JSON.parse(File.read(telemetry_health_path))
assert_contract(
  telemetry_health["uid"] == "agent-comparison-telemetry-health",
  "Telemetry Health UIDが固定値ではありません"
)
assert_contract(telemetry_health["refresh"] == false, "Telemetry Healthの自動refreshが無効ではありません")
assert_contract(
  telemetry_health.dig("time", "from") == "now-1h" &&
    telemetry_health.dig("timepicker", "refresh_intervals") == [] &&
    telemetry_health.dig("timepicker", "time_options") == %w[5m 15m 30m 1h 3h 6h],
  "Telemetry Healthが最大6時間のbounded timepickerではありません"
)

health_row_titles = Array(telemetry_health["panels"]).select { |panel| panel["type"] == "row" }.map { |panel| panel["title"] }
assert_contract(
  health_row_titles == ["Pipeline reception", "Normalization & data quality", "Queue & export", "Component health"],
  "Telemetry Healthの情報階層が不正です: #{health_row_titles.join(' -> ')}"
)
required_health_titles = [
  "最終ログ観測（エージェント・クライアント別）",
  "Accepted / refused records",
  "観測元ごとの受信状態",
  "Dropped records",
  "Partial normalization",
  "Unknown event / client",
  "Token derivation errors",
  "Queue size / capacity",
  "Export failure / pending retry",
  "Component health"
].freeze
health_data_panels = data_panels(telemetry_health)
health_panels_by_title = health_data_panels.to_h { |panel| [panel["title"], panel] }
missing_health_panels = required_health_titles - health_panels_by_title.keys
assert_contract(missing_health_panels.empty?, "Telemetry Health必須panelがありません: #{missing_health_panels.join(', ')}")

health_data_panels.each do |panel|
  description = panel["description"].to_s
  assert_contract(description.include?("N/A:"), "Telemetry Healthに未観測=N/Aの説明がありません: #{panel['title']}")
  assert_contract(panel.dig("fieldConfig", "defaults", "noValue") == "N/A", "Telemetry Healthの未観測表示がN/Aではありません: #{panel['title']}")
end

internal_metric_names = health_data_panels
  .select { |panel| datasource_uid(panel["datasource"]) == "prometheus" }
  .flat_map { |panel| panel_expressions(panel) }
  .flat_map { |expression| expression.scan(/\botelcol_[a-z0-9_]+\b/) }
  .uniq
observed_internal_metric_names = %w[
  otelcol_receiver_accepted_log_records
  otelcol_receiver_refused_log_records
  otelcol_processor_filter_logs_filtered
  otelcol_processor_filter_datapoints_filtered
  otelcol_exporter_queue_size
  otelcol_exporter_queue_capacity
  otelcol_exporter_send_failed_log_records
  otelcol_exporter_send_failed_metric_points
  otelcol_exporter_sent_metric_points
].freeze
unexpected_metric_names = internal_metric_names - observed_internal_metric_names
assert_contract(unexpected_metric_names.empty?, "隔離:18888で未確認のCollector metricがあります: #{unexpected_metric_names.join(', ')}")
required_internal_metric_names = %w[
  otelcol_receiver_accepted_log_records
  otelcol_receiver_refused_log_records
  otelcol_processor_filter_logs_filtered
  otelcol_processor_filter_datapoints_filtered
  otelcol_exporter_queue_size
  otelcol_exporter_queue_capacity
  otelcol_exporter_send_failed_log_records
  otelcol_exporter_send_failed_metric_points
].freeze
missing_internal_metric_names = required_internal_metric_names - internal_metric_names
assert_contract(
  missing_internal_metric_names.empty?,
  "Telemetry Healthに必須Collector metricがありません: #{missing_internal_metric_names.join(', ')}"
)

counter_metric_names = %w[
  otelcol_receiver_accepted_log_records
  otelcol_receiver_refused_log_records
  otelcol_processor_filter_logs_filtered
  otelcol_processor_filter_datapoints_filtered
  otelcol_exporter_send_failed_log_records
  otelcol_exporter_send_failed_metric_points
].freeze
counter_metric_names.each do |metric_name|
  expressions = health_data_panels.flat_map { |panel| panel_expressions(panel) }
    .select { |expression| expression.include?(metric_name) }
  unless !expressions.empty? && expressions.all? { |expression|
    expression.include?("increase(") && expression.include?("[$__range]")
  }
    task9_fix_1_failures << "counter #{metric_name}が選択期間のincreaseではありません"
  end
end
%w[otelcol_exporter_queue_size otelcol_exporter_queue_capacity].each do |metric_name|
  if health_data_panels.flat_map { |panel| panel_expressions(panel) }
      .any? { |expression| expression.include?(metric_name) && expression.include?("increase(") }
    task9_fix_1_failures << "gauge #{metric_name}へincreaseが適用されています"
  end
end

internal_panels = health_data_panels.select do |panel|
  panel_expressions(panel).any? { |expression| expression.include?("otelcol_") }
end
assert_contract(!internal_panels.empty?, "Collector内部metric panelがありません")
internal_panels.each do |panel|
  description = panel["description"].to_s
  assert_contract(
    description.include?("0.116.1") && description.include?(":8888/metrics") && description.include?("version"),
    "Collector内部metricのversion/確認方法がありません: #{panel['title']}"
  )
end

component_panel = health_panels_by_title.fetch("Component health")
component_query = panel_expressions(component_panel).join("\n")
%w[otel-collector otel-collector-internal loki prometheus].each do |job|
  assert_contract(component_query.include?(%(up{job="#{job}"})), "component healthに実job #{job}がありません")
end
component_text = component_panel.to_json
assert_contract(
  component_text.include?("Down") && component_text.include?("Up") && component_text.include?("N/A"),
  "component healthがdown/Up/N/Aを区別していません"
)

omp_last_seen = health_panels_by_title.fetch("観測元ごとの受信状態")
omp_last_seen_columns = omp_last_seen.fetch("transformations").find { |t| t["id"] == "organize" }.dig("options", "renameByName")
assert_contract(
  omp_last_seen_columns["last_reception"] == "最終受信（Prometheus が増加を観測した時刻）" &&
    omp_last_seen_columns["last_report"] == "最終報告" &&
    omp_last_seen_columns["last_log"] == "最終ログ観測" &&
    omp_last_seen_columns.values_at("rejected", "expired") == ["拒否", "期限外"] &&
    omp_last_seen.dig("fieldConfig", "defaults", "mappings").any? { |m| m.dig("options", "-1", "text") == "判定不能" } &&
    omp_last_seen.fetch("description").include?("判定不能（監視の欠落あり）") &&
    omp_last_seen.fetch("description").include?("未計測"),
  "omp の最終受信、最終報告と判定不能を区別していません"
)
delivery = health_panels_by_title.fetch("Accepted / refused records")
delivery_expressions = panel_expressions(delivery).join("\n")
%w[accepted rejected retransmitted expired].each do |outcome|
  assert_contract(delivery_expressions.include?(%(omp_delivery_records_total{outcome="#{outcome}"})), "omp の #{outcome} がありません")
end
assert_contract(
  delivery_expressions.include?('omp_receiver_records_total{outcome="invalid"}') &&
    delivery.fetch("targets").any? { |t| t["legendFormat"] == "Collector 拒否（全観測元の合計）" } &&
    delivery.fetch("targets").any? { |t| t["legendFormat"] == "{{source}} 再送の到着（参考）" && t["expr"].include?('omp_receiver_records_total{outcome="retransmitted"}') } &&
    delivery.fetch("targets").any? { |t| t["legendFormat"] == "{{source}} 受信口の実際の重複" } &&
    delivery.fetch("targets").any? { |t| t["legendFormat"] == "{{source}} 保存先の物理重複" } &&
    delivery.dig("fieldConfig", "defaults", "mappings").any? { |m| m.dig("options", "-2", "text") == "未計測" },
  "omp の受信時の不正と、計測できない保存先での重複を区別していません"
)
last_seen_query = panel_expressions(health_panels_by_title.fetch("最終ログ観測（エージェント・クライアント別）")).join("\n")
assert_contract(
  last_seen_query.include?("__timestamp__") && last_seen_query.include?("agent, client"),
  "last seenがagent/client別のLoki entry timestampではありません"
)
partial_query = panel_expressions(health_panels_by_title.fetch("Partial normalization")).join("\n")
assert_contract(partial_query.include?('normalization_status="partial"') && partial_query.include?("event_id"), "partial eventをdistinct集計していません")
unknown_query = panel_expressions(health_panels_by_title.fetch("Unknown event / client")).join("\n")
assert_contract(
  unknown_query.include?('unknown_event="true"') &&
    !unknown_query.include?('source_event="unknown"') &&
    unknown_query.include?('client="unknown"'),
  "provider catalog外event markerとunknown clientを分けて表示していません"
)
token_error_query = panel_expressions(health_panels_by_title.fetch("Token derivation errors")).join("\n")
assert_contract(
  token_error_query.include?("reported_total_tokens") && token_error_query.include?("derived_total_tokens") &&
    token_error_query.include?("logical_input_tokens") && token_error_query.include?("output_tokens") &&
    token_error_query.include?("event_id"),
  "token derived欠損/reported mismatchをdistinct検出していません"
)
{
  "Partial normalization" => partial_query,
  "Unknown event / client" => unknown_query,
  "Token derivation errors" => token_error_query
}.each do |title, query|
  unless query.include?("or on (") && query.include?("* 0") && !query.include?("vector(0)")
    task9_fix_1_failures << "#{title}が観測済みbaseline=0と未観測=N/Aを区別していません"
  end
end
unless panel_expressions(health_panels_by_title.fetch("Token derivation errors")).all? { |query|
  query.include?('usage_scope="model_response"')
} && token_error_query.scan('derived_total_tokens != ""').length >= 2
  task9_fix_1_failures << "Token derivation errorsがmodel_response限定またはderived_total_tokens欠損検出ではありません"
end

%w[Partial\ normalization Unknown\ event\ /\ client].each do |title|
  panel = health_panels_by_title.fetch(title)
  unless has_fixed_color?(panel, ".*claude_code.*", claude_color) &&
         has_fixed_color?(panel, ".*codex.*", codex_color)
    task9_fix_1_failures << "#{title}のraw agent legendへdual-lane色が適用されません"
  end
end

agent_legend_panels = health_data_panels.select do |panel|
  Array(panel["targets"]).any? { |target| target["legendFormat"].to_s.include?("{{agent}}") }
end
expected_agent_legend_titles = [
  "最終ログ観測（エージェント・クライアント別）",
  "Partial normalization",
  "Unknown event / client",
  "Token derivation errors"
].freeze
unless agent_legend_panels.map { |panel| panel["title"] }.sort == expected_agent_legend_titles.sort
  task9_fix_2_failures << "Healthのagent展開panel列挙が不正です: #{agent_legend_panels.map { |panel| panel['title'] }.join(', ')}"
end
agent_legend_panels.each do |panel|
  unless has_fixed_color?(panel, ".*claude_code.*", claude_color) &&
         has_fixed_color?(panel, ".*codex.*", codex_color)
    task9_fix_2_failures << "Healthのraw agent legendへdual-lane色が適用されません: #{panel['title']}"
  end
end
dropped_query = panel_expressions(health_panels_by_title.fetch("Dropped records")).join("\n")
%w[
  filter/drop_sensitive_events
  filter/drop_unsafe
  filter/drop_reserved_count_metric
  filter/drop_invalid_count_metrics
].each do |filter_name|
  assert_contract(dropped_query.include?(filter_name), "drop panelにfilter #{filter_name}がありません")
end

legacy_tools = JSON.parse(File.read(legacy_tools_path))
legacy_loki_panels = data_panels(legacy_tools).select { |panel| datasource_uid(panel["datasource"]) == "loki" }
assert_contract(
  legacy_tools["description"].to_s.include?("旧schema") &&
    legacy_tools["description"].to_s.include?("Loki保持期間") &&
    legacy_tools["description"].to_s.include?("削除可能"),
  "Tools & Activityに30日dual-schema移行説明がありません"
)
new_legacy_targets = []
legacy_loki_panels.each do |panel|
  old_targets, new_targets = Array(panel["targets"]).partition { |target| !target["expr"].to_s.include?('schema_version="1"') }
  assert_contract(!old_targets.empty?, "旧schema targetが削除されています: #{panel['title']}")
  assert_contract(!new_targets.empty?, "新schema targetがありません: #{panel['title']}")
  new_targets.each do |target|
    expression = target["expr"].to_s
    assert_contract(expression.include?('schema_version="1"') && expression.include?('agent="claude_code"'), "新schema targetの起点が不正です: #{panel['title']}")
    new_legacy_targets << target
  end
end

new_legacy_text = new_legacy_targets.to_json
%w[tool_native tool_category operation session_id duration_ms success].each do |field|
  assert_contract(new_legacy_text.include?(field), "新schema Tools & Activityにsafe field #{field}がありません")
end
%w[command_category file_path search_pattern].each do |field|
  assert_contract(new_legacy_text.include?(field), "新schemaのraw詳細代替field #{field}がありません")
end
%w[raw_args raw_output arguments args output prompt patch tool_parameters tool_params tool_output].each do |field|
  assert_contract(!new_legacy_text.match?(/\b#{Regexp.escape(field)}\b/i), "新schema targetに禁止field #{field}があります")
end
assert_contract(
  !new_legacy_text.match?(%r{/(?:Users|home)/|[A-Za-z]:\\\\Users\\\\}),
  "新schema targetにabsolute pathがあります"
)

legacy_panels_by_title = legacy_loki_panels.to_h { |panel| [panel["title"], panel] }
api_error_targets = Array(legacy_panels_by_title.fetch("API エラー / 拒否 (Loki)")["targets"])
new_refusal_query = api_error_targets.find { |target| target["refId"] == "D" }&.fetch("expr", "").to_s
unless new_refusal_query.include?('source_event="api_refusal"') &&
       !new_refusal_query.include?('source_event="claude_code.api_refusal"')
  task9_fix_1_failures << "Tools API refusal新targetが実保存値api_refusalを参照していません"
end

{
  "API エラー / 拒否 (Loki)" => {"C" => "5m", "D" => "5m"},
  "ツール別 失敗回数 (期間)" => {"B" => "$__interval"}
}.each do |title, target_windows|
  targets = Array(legacy_panels_by_title.fetch(title)["targets"])
  target_windows.each do |ref_id, expected_window|
    target = targets.find { |candidate| candidate["refId"] == ref_id }
    unless target && target["queryType"] != "instant" && target["instant"] != true &&
           target["expr"].to_s.include?("[#{expected_window}]") &&
           target["expr"].to_s.include?("event_id")
      task9_fix_1_failures << "legacy timeseries #{title}/#{ref_id}が旧window/range modeとevent_id dedupeを維持していません"
    end
  end
end

unless task9_fix_1_failures.empty?
  task9_fix_1_failures.each { |failure| warn "NG: #{failure}" }
  exit 1
end
unless task9_fix_2_failures.empty?
  task9_fix_2_failures.each { |failure| warn "NG: #{failure}" }
  exit 1
end

puts "dashboard契約: OK (#{dashboards.length} dashboards, #{overview_data_panels.length} overview panels)"
RUBY
