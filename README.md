# Claude Code / Codex Telemetry Dashboard（local, Grafana）

Claude CodeとCodexのOpenTelemetry telemetryをローカルDockerで受け、正規化済みの安全なschemaをGrafanaで比較する個人用stack。

このstackが観測するのはtoken、cache、調査・編集行動、実行の安定性であり、成果物の品質やagentの勝敗は自動判定しない。Codexのcost情報は共通schemaにないため、agent間のコスト比較も行わない。

## 構成

- OTel Collector（contrib）: OTLPを受信し、safe schemaへ正規化してmetricsをPrometheus、logsをLokiへ転送する。
- Prometheus: metricsを既定90日保存する。
- Loki: logsを既定30日保存する。新schemaは正規化済みmetadataだけを保存する。
- Grafana: 既存3 dashboardとAgent Comparison 6 dashboard、合計9 dashboardをprovisioningする。
- セッション照会: Docker 内の読み取り専用の Loki 互換サービス。Grafana の標準 Loki データソースから受けたセッション集計を Loki の保存済み観測から作る。保存先と Grafana プラグインは追加しない。

既存のClaude Code向けdashboardは次の3枚。

- Overview
- Cost & Tokens
- Tools & Activity

Agent Comparisonは次の6枚。

- 全体比較
- トークンとキャッシュ
- 調査・編集行動
- 自律性・安定性
- 同一タスクのSession比較
- Telemetry Health

Collectorの永続queueはrepository直下の`data/otelcol`へ保存する。Collector内部metricsの`:8888`はDocker network内のPrometheusだけがscrapeし、hostへ公開しない。host公開するCollector endpointはOTLP、exporter metrics、healthだけである。

## セットアップ

```bash
cp .env.example .env     # 必要ならhost側portと保持期間を編集
make up                  # stack起動
```

Grafanaは既定で http://localhost:3005 （admin / admin）。portを変える場合は`.env`の`GRAFANA_PORT`を編集して`make reload`する。

## Claude Code設定

`claude-settings-snippet.json`の`env`を`~/.claude/settings.json`の既存`env`へ手動でmergeする。既存の設定をファイル全体で置き換えない。

`OTEL_LOG_TOOL_DETAILS=1`によりClaude Code側ではraw tool detailが生成され、Bash command、tool input、file pathなどが送信元eventに含まれ得る。このrepositoryでは必ず同梱Collectorを通し、raw bodyを捨ててsafe schemaを再構築してからLokiへ保存する。別のOTLP endpointへ直接送る場合、このprivacy保証は適用されない。

設定後は、既存のClaude Code CLI、Desktop、IDE processをすべて終了してから起動し直す。新しいprocessだけが変更後の環境変数を読む。

## Codex設定

OpenAI公式仕様ではproject-local `.codex/config.toml`の`otel`は無視される。`codex-config-snippet.toml`はuser-levelの`~/.codex/config.toml`へ手動mergeするための断片であり、そのままcopyして既存の`[otel]` table全体を置き換えるファイルではない。

既存の`[otel]`がある場合は、次の3 keyだけを同じtableへ統合する。

```toml
[otel]
log_user_prompt = false
exporter = { otlp-grpc = { endpoint = "http://localhost:4317" } }
metrics_exporter = { otlp-grpc = { endpoint = "http://localhost:4317" } }
```

この断片はraw user promptをexportせず、logsとmetricsをlocalhostのOTLP gRPC receiverへ送る。認証情報やheaderは含まない。

merge後はCodex CLI、Desktop、IDE processを完全に終了して起動し直す。Telemetry HealthのLast seenと各dashboardの`originator` / `session_source`で、CLI、Desktop、IDEから届いた実値を確認する。

Codex設定の公式source:

- [Configuration Reference](https://learn.chatgpt.com/docs/config-file/config-reference)
- [Advanced Configuration](https://learn.chatgpt.com/docs/config-file/config-advanced#observability-and-telemetry)

## omp の観測元

`make omp-send` は、モデルを呼ばない `omp stats --summary` で統計を同期してから、`~/.omp/stats.db` の応答・ツール完了の表を読み取り専用で取得する。
同期が失敗した回は送信しない。既定の送信先は `127.0.0.1:4318` の Collector で、ポートを変えた場合は同じ `OTLP_HTTP_PORT` を `make omp-send` に渡す。

観測として送るのは発生時刻、登録済み観測元・記録・最上位セッションのキー、連番、役割、検証済みのモデルと提供元、使用量、操作の分類と成否に限る。
配送の集計にだけ使う観測スロットと再送の印は、Loki の記録から除く。
セッションファイルは読まず、パス・タイトル・会話の本文・ツールの対象や入出力を送らない。
送信元の登録キーと連番は `${XDG_STATE_HOME:-$HOME/.local/state}/llm-dashboard/omp.db` に保存する。
同じ記録を識別するため、このファイルは同期や再起動の際に取り直さない。
Health の観測スロットは既定で `omp_local` とする。
ローカルの別登録を使う場合は、異なる台帳を `OMP_TELEMETRY_STATE` で指定し、`OMP_TELEMETRY_SLOT` に `omp_local_2` から `omp_local_8` までの使っていない値を割り当てる。
Prometheus には登録キーを出さず、この有限のスロットで表示する。

発生時刻が30日以内でまだ受理を確認していない観測を送信する。
現在より未来の記録は発生時刻に達するまで送らない。
送れずに期限を過ぎた記録は期限外として一度だけ数え、以前に受理を確認した記録は含めない。
Health の期限外は、この観測元の台帳に期限外として記録した全件を示す。今回新たに期限外になった件数ではない。
ほかの配送件数は観測スロットごとに台帳に累積し、利用がなかった回も同じ累積を報告する。
報告の応答が失われても、次回は差分を足し直さず、台帳の最新の累積を送る。
遅延は前回の同期開始より前に発生し、新しく受理を確認した記録を指す。受理済みの記録の更新は遅延ではない。
発生時刻は送信時刻で置き換えない。

Health の「再送の到着（参考）」は、送信元の印が付いていて、受信口の検査を通った到着を観測元ごとに数える。
選択期間内にその累積を取得できなければ、Loki に配送できていても、再送の到着件数を `0` と表示しない。
送信元は、HTTP 要求を送り切ったものの受理を確認できなかった記録を、同じ内容で送り直すときに印を付ける。
ローカルの書き込みが完了しても、相手に届いたことの証明にはならない。
接続や書き込みに失敗しただけの記録や、内容を更新して初めて送る記録には印を付けない。
受理を確認した内容は台帳に残るため、通常の同期では送り直さない。
受信口は過去の到着と照合せず、Loki での物理的な保存の重複も配送の計数からは分からないため、どちらの重複件数も「未計測」とする。
「再送の到着（参考）」は使用量の重複排除の件数ではない。

送信前に除いた不正な行と受信口で除外した行は、それぞれ理由別に数える。
不正な値は報告に含めない。

「最終受信（Prometheus が増加を観測した時刻）」は、観測元ごとの同期 Loki exporter の送信成功カウンタが増えたことを Prometheus が観測した時刻を示す。
Loki の成功応答が無かった配送はこのカウンタに含めない。受信口で再送の印が付いた到着を数える「再送の到着（参考）」とは別の値である。
粒度は15秒のスクレイプ間隔で、個々のイベントの受付時刻や Loki の保存時刻ではない。
累積値の増加を確認できないときや、その後の監視の欠落やリセットで最新の受信を確かめられないときは「判定不能」とする。
「最終報告」は Collector が配送報告を受けた時刻を示し、報告だけでは「最終受信」は進まない。
同期に失敗した回は報告も送らない。
「利用なし」は、受信の監視が途切れず、選択期間内の最後の配送報告が成功して新しい記録が0件だった場合だけ表示する。
累積件数がゼロという意味ではない。
「未受信」は、期間の両端を含め取得成功と受信カウンターが30秒を超えて途切れず、その期間に増加が無かった場合だけ表示する。
監視が途切れた場合は、最後の配送報告が新規0件でも受信の有無は「判定不能（監視の欠落あり）」とする。
選択期間内の欠落の前後でカウンターがリセットされずに増えたと確認できた場合は、差を「観測分」とし、欠落中の増加の時刻は示さない。
欠落の前後で起点も累積値も同じなら、受信の有無は判定不能のまま、欠落前に確認した最終受信の時刻を示す。
新しいカウンターを取得する前に Collector の再起動を観測した場合も、再起動前に確認した増加は「観測分」として示すが、最終受信は判定不能とする。
Claude Code と Codex の時刻は、Loki にログが残った時刻を示す「最終ログ観測」である。
観測元別の拒否と期限外は未計測で、OTLP 受信口が拒否した件数は全観測元の合計を別に表示する。
Loki への非同期配送の失敗は、この拒否件数に含まれない。
旧2観測元の「到着なし」は、利用がなかったことを示さない。

### omp の定期送信

macOS では、普段使う利用者アカウントで定期送信を設定する。
管理者権限は不要。

```bash
make omp-schedule-install
make omp-schedule-uninstall   # 定期送信を止めるとき
```

利用者の LaunchAgent が、登録時と以後15分ごとに `make omp-send` と同じ送信処理を実行する。
15分は実行間隔であり、Mac のスリープや Collector の停止中に到着することまでは保証しない。
ログは `~/Library/Logs/com.llm-dashboard.omp.log` に件数と成功・失敗の状態だけを残す。
定期送信を外しても、再送の判定に使う台帳は残す。

## Privacy境界

新schemaのLoki logへ保存するのは、比較とhealth確認に必要な閉じたsafe fieldだけである。主な保存対象は次のとおり。

- `agent`、`client`、event種別、正規化状態、source event
- SHA-256で一意化した`event_id`、時刻、duration、success
- model、workspace、originator、session source、approval/sandbox policyの許可値
- logical input、cached/uncached input、cache write、output、reasoningなどのtoken count
- tool category、operation、confidence、安全なrelative pathやplain search pattern
- 最大256文字のopaqueな`session_id`
- `event_id_basis`（`source_id` / `derived`）。event idの由来を示す
- `tool_args_shape`（`json` / `plain` / `absent`）。引数の**形だけ**を示す。内容は保存しない。path抽出が空だったときに、agent側の引数形が変わったのか抽出regexの問題なのかを切り分けるために使う

pathの正規化は次の2段階になる。

- workspace root（Codexの`workdir`、`repo.root`、`cwd`）が分かる場合はroot相対path（`path_scope=workspace`）
- 作業ディレクトリが不明な絶対パスは、利用者を特定する要素を除ける場合に末尾の最大2要素を残す（`path_scope=relative_tail`）。
  たとえば `/Users/<user>/repo/cappa/app/main.ts` は `app/main.ts` になる。
  ホーム付近のパスや、作業ディレクトリを符号化した Claude Code のプロジェクト保存先は保存しない。
- ファイル数は下限を表示する。
  同一セッションで `src/app/main.ts` と `app/main.ts` を観測した場合、後者が同じファイルを指す可能性があるため、別の1件としては足さない。

`session_id`は同一taskの手動比較に使うためLokiのJSON本文だけへ保存する。indexed Loki labelや新規Prometheus labelにはしない。

次は保存しない。

- raw user prompt、tool output、args、arguments、parameters
- raw command、patch本文、absolute path、home/cwd（`arguments` / `tool_input`から取り出すのはcommand category判定と末尾pathだけで、command本文は保存しない）
- API key、token、passwordなどのsecret
- user、account、organization、tenantのID・名前・email
- raw request/response bodyやerror detail

`make smoke` のプライバシー監査は、正規化済みの schema 1 と omp の schema 2 を対象にし、違反件数だけを表示する。
保存内容や移行前の未正規化ログは表示しない。

## 動作確認

```bash
make test         # config、dashboard、隔離telemetry fixtureの全test
make smoke        # production stackと既存dataをread-only確認
make names        # Prometheusの4 metric prefixを列挙
make smoke-live   # 明示時だけClaude/Codexの短いlive sessionを生成
```

`make smoke`はLLM clientを起動せず、sleep、fixture投入、container reload/recreateも行わない。次をread-onlyで確認する。

- Docker Compose service state
- Collector health、Prometheus ready、Loki ready、Grafana health
- `claude_code`、`codex`、`agent_telemetry` metric familyの受信状況
- `schema_version=1` logのagent別受信状況
- 新schemaのprivacy違反

metric/logがまだ届いていない場合は`未受信`と表示してexit 0にする。service unhealthy、health/API failure、Loki query failure、privacy違反はexit 1になる。

`make names`はPrometheus APIから`claude_code`、`codex`、`agent_telemetry`、`otelcol`の各prefixを列挙する。prefix未受信はexit 0、API failureはexit 1である。endpointは`.env`の固定値を再実装せず、`docker compose port`から解決する。

### live smoke

`make smoke-live`はsubscription tokenを使う明示的な操作であり、自動testや`make smoke`からは呼ばれない。commandがないclientは`SKIP`、存在するclientの実行失敗はexit 1として報告する。

実行するheadless commandは固定している。

```bash
claude -p "reply with the single word: pong"
codex exec --sandbox read-only --skip-git-repo-check "Reply with the single word: pong"
```

両commandの後に15秒待ち、read-onlyの`make smoke`相当を実行する。

## 比較dashboardの読み方

最初に全体比較で同じ期間・agent/client・workspace・model・originator・session sourceを選ぶ。欠損やprovider非対応は0ではなくN/Aであり、条件差を勝敗として解釈しない。

### Tokenとcache

共通比較は`usage_scope="model_response"`だけを対象にし、同じ`event_id`の再送は1件へ重複排除する。

- Claude Codeのlogical inputは、uncached input、cache read、cache writeを合わせた入力量。
- Codexのlogical inputはreported input totalで、uncached inputはlogical inputからcached inputを引いた値。
- reasoning outputはoutputの独立した内訳。derived totalへ再加算しない。Claude Codeで未観測なら0 barではなくN/A。
- Cache Read Ratioは`100 × sum(cached_input_tokens) / sum(logical_input_tokens)`。responseごとのratio平均ではない。
- Cache利用応答率は`cached_input_tokens > 0`のdistinct response数を、cache fieldが揃うdistinct token response数で割る。
- Cache Reuse Factorは`sum(cached_input_tokens) / sum(cache_write_input_tokens)`。

分母0、必要field欠損、coverage不完全はN/A。`cached_input_tokens=0`を観測した場合だけ0として扱える。

Warm Response Cache Read Ratioは、sessionの最初のmodel responseを除いた2件目以降について、cached input合計をlogical input合計で割る。responseが1件だけ、session ID欠損、分母0、同時刻の初回候補、cache/logical field不完全は除外する。query-time exact計算が重いため、選択期間末尾から直近6時間に固定し、自動refreshしない。

### 調査・編集指標

- `exact`: 専用toolの構造化fieldなど、operation/pathを直接観測できたevent。
- `heuristic`: closed ruleで分類したevent。raw promptやraw commandから推測しない。
- `Lower Bound`: safeな単一`file_path`で確認できた最小件数。複数targetやredacted pathを完全数として扱わない。
- `Coverage`: 必要なsafe path/target fieldを持つreference eventの割合。coverageが低い場合は件数差より先に観測欠損を確認する。

write eventはreference eventへ含めない。検索patternはplain ASCII literalの狭いallowlistだけが保存対象で、regex metacharacterやunsafe値はredactedになる。

## 同一taskのSession比較

Session ComparisonでClaude CodeとCodexの2つのsession IDを手動選択し、同じtaskのresponse/token/tool/reliabilityを左右で比較する。候補はagentを固定して期間内eventから作られ、候補がない場合だけ左右別のtextbox fallbackへ保存済みopaque IDを入力する。候補とfallbackが両方空ならN/Aである。

session IDはLoki JSON本文にだけありindexed labelではないため、広い期間の候補取得や比較はLoki scanを伴う。最大6時間のtimepicker内で、workspace/model/clientを先に絞る。

## Telemetry Health

問題調査は次の順で読む。

1. Last seenとaccepted/refusedでpipelineへ届いたか確認する。
2. partial、unknown、token derivation error、dropで正規化/data qualityを確認する。
3. queue size、export failure、pending retryで送信詰まりを確認する。
4. component healthでCollector exporter/internal、Loki、Prometheusのscrape状態を確認する。

0は「観測済みで問題なし」、N/Aは「series/event未観測」、Downは「観測済みで停止」を表す。Collector内部metric名は0.116.1で確認した値でversion依存のため、更新時はDocker network内部の`:8888/metrics`を再確認する。

## 対応しているagent schema

正規化はagent側の実送信schemaに追従する。検証時点の対象は Codex CLI 0.149.0 と Claude Code 2.1.x。

### Codex 0.149.0

| 送信内容 | 正規化 |
| --- | --- |
| `event.name=codex.sse_event` + `event.kind=response.completed` | `source_event=codex.sse_event:response.completed`、`event_kind=token_usage` |
| `input_token_count` / `output_token_count` / `tool_token_count`（Display整形の文字列） | 整数へ変換。`tool_token_count`がtoken合計 |
| `cached_token_count` / `cache_write_token_count` / `reasoning_token_count`（整数） | そのまま |
| `conversation.id`（`session.id`は送られない） | `session_id` |
| LogRecord.timestampが未設定（`observed_time`のみ） | `observed_time`へfallback |
| `originator=codex-tui` | `client=cli` |
| `codex.tool_result`の`arguments`（`cmd` / `workdir` / `input`） | command category、workspace、対象path、patch対象 |
| freeform tool（`ToolPayload::Custom`）の`arguments`はJSONではなく生の入力 | `apply_patch`はpatch本文がそのまま届くため、そのまま対象path抽出へ渡す |
| `tool_name=exec`（code mode） | `tool_category=code_mode`。内側の`exec_command`と二重計上しない |
| 分類対象外のtool（`update_plan`等）の`codex.tool_result` | `tool_category=other`。tool名は`skill_name`と同じ境界で検証して残す |
| `codex.tool_decision` / `codex.sandbox_outcome`（`tool_name`を持つ） | tool分類は`codex.tool_result`だけに限定する。tool_decisionは`event_kind=approval` |
| `duration_ms` / `success` / `attempt`（文字列） | 数値 / 真偽値。`/models` endpointの`attempt`は0始まり |
| native metric `codex.turn.token_usage`（Histogram + `token_type`） | `token_type`をlabelとして保持する |

`token_type`を落とすとprometheus exporterが `Dropped misaligned histogram datapoint` でdatapointを捨てるため、closed allowlistへ含めている。

### Claude Code 2.1.x

| 送信内容 | 正規化 |
| --- | --- |
| `duration_ms` / `success`（文字列） | 数値 / 真偽値 |
| `tool_use_id` / `request_id` | source identifier |
| `tool_input` / `tool_parameters`（`file_path` / `path` / `pattern` / `command`） | 参照path、search pattern、command category |
| `hook_execution_start` / `hook_execution_complete` | 既知event |
| cwd / repo rootを送らない | 絶対pathは`path_scope=relative_tail` |

### 既知の制限

- `search_pattern` は Claude Code の Grep と Glob が送る専用フィールドだけから取る。
  シェルコマンドでは、検索語やスクリプトと区別できるファイル引数だけを残す。
  コマンドやオプションの意味を判定できない場合、参照パスは保存しない。
- `;` や `|` を含む複合commandはpathを取り出さない（先頭commandのcategoryのみ）
- `path_scope=workspace`にはworkspace root不明の相対pathも含まれる。実際にroot相対かどうかは`workspace_basis`（`repo` / `cwd` / `unknown`）で判別する

### 正規化品質の見方

`normalization_status=partial` は「入力はあるが安全に正規化できなかった」場合だけを指す。source identifierの**不在**はpartialにせず、`event_id_basis=derived` で表す。

## 制約と移行期間

- Codexのcostを推測せず、agent間のcost比較を行わない。既存Cost & TokensはClaude Code固有dashboardとして残す。
- 品質score、winner、順位などの自動勝敗を作らない。
- Loki詳細保持は既定30日、Prometheus保持は既定90日。
- 旧Claude raw logは30日の保持期間中、Tools & Activityの旧/new targetを併記する。保持期間後に旧targetを削除できる。
- user/account識別属性を持つ旧Prometheus seriesは新規生成せず、90日の保持期間で自然失効させる。

## Dataの永続化と停止・削除

metrics、logs、Grafana DB、Collector queueは、このrepository直下の`./data/`（`data/prometheus`、`data/loki`、`data/grafana`、`data/otelcol`）へbind mountする。containerを止めても消えず、`docker compose down -v`でもhost directoryは残る。backupは停止後にrepository直下の`./data/`をcopyする。

```bash
make down              # container停止。dataは残る
docker compose down -v # container削除。bind mountのdataは残る
```

repository直下の`./data/`を削除すると、保存済みtelemetryとqueueは復旧できない。削除対象がこのrepositoryの明示的な`./data/`であることを確認した場合だけ削除する。本手順では自動削除commandを提供・実行しない。

## Config変更と自動起動

`docker-compose.yml`はconfigをbind mountするため、config fileを編集しても稼働中containerは自動で再作成されない。反映時は次のいずれかを明示実行する。

```bash
make reload
docker compose up -d --force-recreate otelcol
make down && make up
```

Collector、Prometheus、Loki、Grafanaの4 runtime serviceは`restart: unless-stopped`。Docker Desktopの「Start Docker Desktop when you sign in to your computer」を有効にすれば、明示的に`make down`していないruntime containerはDocker起動時に復帰する。

保持期間の変更箇所:

- Prometheus: `.env`の`PROMETHEUS_RETENTION`を変更して再作成する。
- Loki: `loki/config.yaml`の`limits_config.retention_period`を変更して再作成する。

## Rollback

Codex telemetry送信だけを止める場合は、user-level `~/.codex/config.toml`の既存`[otel]`で両exporterを`none`へ戻し、CLI、Desktop、IDEを完全に再起動する。

```toml
[otel]
exporter = "none"
metrics_exporter = "none"
log_user_prompt = false
```

repository側のTask 10変更を戻す場合は、対象commitを`git revert <commit SHA>`で打ち消す。稼働構成へ反映する必要がある場合だけ、revert後に`make reload`する。既存dataは削除しない。

## Troubleshooting

- **dashboardが空**: まず`make smoke`で「未受信」とAPI/health failureを区別し、`make names`でprovider/common metric prefixを確認する。実data生成が必要な場合だけ、subscription利用を理解した上で`make smoke-live`を明示実行する。
- **Collectorへ届かない**: Claude/Codex processを完全に再起動したか、OTLP endpointが`http://localhost:4317`か確認する。次に`docker compose logs otelcol`とTelemetry Healthを見る。
- **port競合**: `.env`の各`*_PORT`を変更し、`make reload`する。`smoke`と`names`は`docker compose port`へ追従する。
- **Grafana loginが401**: `data/grafana`の既存DBと`.env`のpasswordが異なる可能性がある。`docker compose exec grafana grafana-cli admin reset-admin-password admin`でresetする。
- **Loki queryが`maximum of series (500) reached`**: dashboardのevent_id重複排除はevent 1件につき1 seriesを作るため、既定の500では実運用データ量で上限に当たる。`loki/config.yaml`の`limits_config.max_query_series`で調整する。
- **Codexのtoken panelが空**: Codex CLIのversionを確認する。0.149.0は`event.name=codex.sse_event` + `event.kind=response.completed`で送るため、旧`codex.sse_event:response.completed`前提の正規化では取得できない。「対応しているagent schema」を参照する。
- **全eventが`normalization_status=partial`**: agent側schemaが正規化の前提とずれている。`docker compose logs otelcol`ではなくLokiのbodyを直接見て、どのfieldが欠落しているかを確認する。
- **古いClaude cumulative metricが空/0**: session終了後にseriesがstale化するため、既存dashboardはsession系列の最終plateauを`max_over_time`してからsumする。custom panelでも素のinstant `sum`や短い`increase`だけで判断しない。
