# graphql-nested_connections 作業手順書

設計書（1_graphql-nested_connections_設計書.md）の v0.1 を実装し、RubyGems に公開するまでの手順。

| 項目 | 内容 |
|---|---|
| 対象 | v0.1 を実装する開発者 |
| 前提の文書 | 1_graphql-nested_connections_設計書.md |
| 使うスパイク | spikes/spike1_next_connections.rb、spikes/spike1_pg_lateral.rb |
| 最終更新日 | 2026-12-20 |

## まず覚えること

1. 実装の前に、手順 1 でスパイクを再現し、SQL が 3 本になることを自分の環境で確かめる
2. Execution::Next と従来の実行エンジンの両方で、同じクエリが同じ JSON を返すことを、テストで毎回確かめる
3. ページの SQL は親の数によらず 1 本に保つ。SQL の本数を数えるテストを先に書く
4. 設計書 §16 の未決事項は、実装の途中で黙って決めない。決めたら設計書を更新する

初回は「準備」から「手順 2」までを通読する。手順 3 以降は、作業している段階の節だけを開けばよい。

## 準備

### 用意するもの

| もの | 版 | 用途 |
|---|---|---|
| Ruby | 3.3（開発）、3.4 と 4.0（CI） | 設計書 §5 の対応範囲 |
| Docker | — | PostgreSQL と MySQL をローカルで動かす |
| PostgreSQL | 16 | ウィンドウ関数版と LATERAL 版の確認 |
| MySQL | 8.4 | CI と同じ版で確認する |

### ローカルの DB を起動する

リポジトリの直下に compose.yml を置く。

```yaml
services:
  postgres:
    image: postgres:16
    environment:
      POSTGRES_PASSWORD: postgres
      POSTGRES_DB: nested_connections_test
    ports: ["5432:5432"]
  mysql:
    image: mysql:8.4
    environment:
      MYSQL_ALLOW_EMPTY_PASSWORD: "yes"
      MYSQL_DATABASE: nested_connections_test
    ports: ["3306:3306"]
```

1. `docker compose up -d` で起動する
2. シェルに `export PGHOST=localhost PGUSER=postgres PGPASSWORD=postgres` を設定する（pg gem が使う libpq は、この環境変数を接続先の既定値として読む）

## 手順 0：Gem の雛形を作る

1. `bundle gem graphql-nested_connections --test=rspec --ci=github --linter=rubocop --mit --changelog --no-coc` を実行する
2. 生成されたモジュール名 `Graphql` を `GraphQL` に直す。対象は lib/graphql/nested_connections.rb、lib/graphql/nested_connections/version.rb、spec/graphql/nested_connections_spec.rb、sig/graphql/nested_connections.rbs の 4 ファイル（Bundler 4.0.18 は `module Graphql` を生成する）
3. gemspec の次の行を直す

```ruby
spec.required_ruby_version = ">= 3.3"
spec.metadata["allowed_push_host"] = "https://rubygems.org"
spec.metadata["rubygems_mfa_required"] = "true"

spec.add_dependency "graphql", ">= 2.6", "< 3"
spec.add_dependency "activerecord", ">= 7.2"
```

4. Gemfile に開発用の依存を追加する

```ruby
gem "sqlite3", ">= 2.1"
gem "pg", ">= 1.6"
gem "mysql2", ">= 0.5"
```

5. activerecord の版ごとに gemfiles/ を作る。gemfiles/activerecord_7.2.gemfile の例：

```ruby
eval_gemfile "../Gemfile"
gem "activerecord", "~> 7.2.0"
```

8.0 と 8.1 も同じ形で作り、graphql の main ブランチ用に gemfiles/upstream_main.gemfile も作る。

```ruby
eval_gemfile "../Gemfile"
gem "graphql", github: "rmosolgo/graphql-ruby", branch: "master"
```

6. `bundle exec rake` を実行し、spec と RuboCop が通ることを確かめる

完了の条件：`bundle exec rake` が成功し、`require "graphql/nested_connections"` で `GraphQL::NestedConnections::VERSION` が読める。

## 手順 1：スパイクを再現する

設計の前提が自分の環境でも成り立つかを、実装の前に確かめる。

1. spikes/ をリポジトリの外に置き、`gem install graphql:2.6.16 activerecord:8.1.4.1 sqlite3 pg` を実行する
2. `ruby spikes/spike1_next_connections.rb` を実行する
3. 出力に次の行があることを確かめる

```
== execute_next: 3 SQL queries
== legacy execute: 3 SQL queries
results identical: true
```

4. `createdb spike1` で PostgreSQL にデータベースを作る
5. `ruby spikes/spike1_pg_lateral.rb` を実行する
6. 出力に `same rows: true` と `helper column leaked into records? false` があることを確かめる

最後の実行（after のカーソルを渡したもの）で、投稿 3（post2）のカーソルの条件が、投稿 1・2（post0、post1）にもかかっていることも見ておく。設計書 §8 で、カーソルを親に結び付ける理由になった挙動である。

完了の条件：上の出力がすべて得られる。違う結果になったら、graphql と activerecord の版を設計書 §3 と比べる。

## 手順 2：CI の行列を組む

1. spec/spec_helper.rb で、環境変数 `DB` から接続先を選ぶ

```ruby
DB_CONFIGS = {
  "sqlite3" => { adapter: "sqlite3", database: ":memory:" },
  "postgresql" => { adapter: "postgresql", database: "nested_connections_test" },
  "mysql" => { adapter: "mysql2", host: ENV.fetch("MYSQL_HOST", "127.0.0.1"),
               username: "root", database: "nested_connections_test" },
}.freeze
ActiveRecord::Base.establish_connection(DB_CONFIGS.fetch(ENV.fetch("DB", "sqlite3")))
```

2. .github/workflows/main.yml を次の内容に置き換える

```yaml
name: CI
on: [push, pull_request]
permissions:
  contents: read
jobs:
  test:
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        ruby: ["3.3", "3.4", "4.0"]
        activerecord: ["7.2", "8.0", "8.1"]
        db: [sqlite3, postgresql, mysql]
    services:
      postgres:
        image: postgres:16
        env:
          POSTGRES_PASSWORD: postgres
          POSTGRES_DB: nested_connections_test
        ports: ["5432:5432"]
        options: >-
          --health-cmd pg_isready --health-interval 10s --health-timeout 5s --health-retries 5
      mysql:
        image: mysql:8.4
        env:
          MYSQL_ALLOW_EMPTY_PASSWORD: "yes"
          MYSQL_DATABASE: nested_connections_test
        ports: ["3306:3306"]
        options: >-
          --health-cmd "mysqladmin ping -h 127.0.0.1" --health-interval 10s --health-timeout 5s --health-retries 10
    env:
      BUNDLE_GEMFILE: gemfiles/activerecord_${{ matrix.activerecord }}.gemfile
      DB: ${{ matrix.db }}
      PGHOST: localhost
      PGUSER: postgres
      PGPASSWORD: postgres
    steps:
      - uses: actions/checkout@v6
        with:
          persist-credentials: false
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: ${{ matrix.ruby }}
          bundler-cache: true
      - run: bundle exec rspec
```

3. graphql の main ブランチを週 1 回動かすワークフローを別に作る。`on: schedule` に `cron: "0 3 * * 1"` を指定し、`BUNDLE_GEMFILE: gemfiles/upstream_main.gemfile` で同じテストを動かす
4. 雛形の spec だけの状態で push し、27 通りのジョブがすべて通ることを確かめる

完了の条件：行列の全ジョブが成功する。Ruby 4.0 と activerecord 7.2 の組み合わせが入らない場合は、`exclude` で外し、理由を README の対応表に書く【要確認】。

## 手順 3：実装する

下の順に作る。前の部品のテストが通ってから次に進む。

| 順 | 作るもの | ファイル | 完了の条件 |
|---|---|---|---|
| 1 | Config と `verify!` | lib/graphql/nested_connections/config.rb | 設計書 §11 の設定の誤りを、すべて ConfigurationError にできる |
| 2 | CursorCodec | cursor_codec.rb | 時刻の値がマイクロ秒まで往復し、壊れた文字列を ExecutionError にする |
| 3 | Planner | planner.rb | 設計書 §9 の表の全行をテストで再現できる |
| 4 | WindowQuery と CountQuery | query/window.rb、query/count.rb | 3 つの DB で、SQL の文字列のテストと実行結果のテストが通る |
| 5 | PreloadedConnection | preloaded_connection.rb | nodes、edges、pageInfo、totalCount が期待どおりに返る |
| 6 | Loader | loader.rb | 親と同じ順・同じ長さの配列を返し、親ごとのエラーを入れられる |
| 7 | Execution::Next 向けのクラスメソッド | dsl.rb | `execute_next` で SQL が 2 本以下になる |
| 8 | 従来の実行エンジン向けの Source | source.rb | `execute` で同じ JSON と同じ SQL 本数になる |
| 9 | DSL（`nested_connection` と `top_n`） | dsl.rb | 設計書 §6.2 の書き方で動く |
| 10 | `scope_items` の適用 | loader.rb | `scope_items` で絞った行だけが返り、件数も同じ条件で数える |
| 11 | 計測イベント | instrumentation.rb | `load.graphql_nested_connections` を購読して、SQL の本数を数えられる |

### 3.1 Config と verify!

1. `Config` に、フィールド名、関連名、並び順、max_page_size、default_page_size、strategy、cursor_scope を持たせる
2. 関連の反映（`reflect_on_association`）は、初回の解決時に行い、結果を Config にキャッシュする（Zeitwerk で型がモデルより先に読まれても動くようにするため）
3. `verify!` では次を確かめる
   - 関連があり、has_many で、through と polymorphic でない（v0.1）
   - 関連のスコープが親を引数に取らない（`reflection.scope&.arity` が 1 以上ならエラー）
   - 並び順の列がすべて NOT NULL
   - max_page_size か default_page_size が、フィールドかスキーマのどちらかに設定されている
4. 外部キー、並び順の列、主キーの順の索引がなければ、警告を出す（エラーにはしない）

### 3.2 CursorCodec

1. `["nc1", 親のキー, 並び順の値..., 主キー]` を JSON にし、`context.schema.cursor_encoder.encode(json, nonce: true)` で符号化する
2. 並び順の値は、列の型の `serialize` で変換してから JSON に入れる
3. 復号で、版の文字列、配列の長さ、親のキーを確かめる。合わなければ `GraphQL::ExecutionError.new("Invalid cursor")` を返す

### 3.3 Planner

1. ページサイズを設計書 §9 の規則で決める。フィールドの設定は `lookahead.field` から読む
2. first が負なら 0 にする（graphql-ruby の connection と同じ扱い）
3. last か before があれば、v0.1 では ExecutionError を返す
4. `lookahead.selects?(:total_count)` の結果を、件数の SQL をすぐ発行するかの判断に使う

### 3.4 WindowQuery と CountQuery

1. 基準の Relation を `子クラス.where(外部キー => 親のID)` に関連のスコープを加えて作る
2. `scope_items` を基準の Relation に適用する（手順 3 の 10 番で実装）
3. after があれば、カーソルの値から設計書 §7.7 の展開形の条件を加える
4. ウィンドウ関数の列を加えた副問い合わせを作り、外側で `__nc_rn <= limit + 1` に絞る
5. `connection.select_all` で実行し、補助列を取り除いてから `klass.instantiate` でレコードを作る
6. 親の ID が 1,000 件を超えたら、1,000 件ごとに分けて実行する
7. CountQuery は、同じ基準の Relation（カーソルの条件を除く）に `group(外部キー).count` をかける

SQL の文字列のテストは、DB ごとに期待値のファイルを分ける。識別子の引用符が DB で違うためである。

### 3.5 PreloadedConnection

1. `GraphQL::Pagination::Connection` を継承し、`nodes`、`has_next_page`、`has_previous_page`、`cursor_for` を上書きする
2. `total_count` は、バッチ全体で共有する遅延読み込みの処理から、親のキーで引く
3. `has_previous_page` は after の有無で決める（設計書 §9）

スパイクの実装（設計書の付録 A）を出発点にしてよい。カーソルの形式だけは §8 の形に変える。

### 3.6 から 3.8 Loader と 2 つの実行エンジン

1. Loader は、親の配列から設計書 §7 の SQL を組み、親と同じ順の `PreloadedConnection` の配列を返す
2. カーソルの親が一致しない親の位置には、`GraphQL::ExecutionError` を入れる
3. DSL が生成するクラスメソッドから Loader を呼ぶ（Execution::Next 用）
4. DSL が生成するインスタンスメソッドから `dataload(Source, config, plan, object)` を呼ぶ（従来の実行エンジン用）
5. Source の `fetch(parents)` から Loader を呼ぶ

`dataload` の最後の引数は読み込むキーである。返り値は読み込み済みの値なので、`.load` を続けて呼ばない。

### 3.9 DSL

1. `nested_connection` が `field` に渡すオプションを固定する：`resolve_batch:`、`extras: [:lookahead]`、`scope: false`、利用者が指定した `max_page_size:` と `default_page_size:`
2. 利用者が `extras` を指定していれば、`:lookahead` を加えた配列にする
3. `order` の最後に主キーがなければ足す
4. `top_n` は `extras` も connection も使わず、`limit` 件のリストを返すフィールドにする

### 3.10 scope_items

1. 返す型（connection 型ならノードの型）の `scope_items` を、基準の Relation に適用する
2. 戻り値が `ActiveRecord::Relation` でなければ ConfigurationError にする
3. `scope_items` で絞った条件は、件数の SQL にも同じように入れる

### 3.11 計測

1. Loader の処理を `ActiveSupport::Notifications.instrument("load.graphql_nested_connections", payload)` で囲む
2. ペイロードに、フィールド名、親の件数、行数、戦略、件数の SQL を発行したかを入れる

## 手順 4：テストをそろえる

### SQL の本数を数える

```ruby
RSpec::Matchers.define :make_sql_queries do |expected|
  supports_block_expectations
  match do |block|
    @count = 0
    callback = ->(*, payload) { @count += 1 unless %w[SCHEMA TRANSACTION].include?(payload[:name]) }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
    @count == expected
  end
  failure_message { "expected #{expected} SQL queries, got #{@count}" }
end
```

### 2 つの実行エンジンの結果をそろえる

```ruby
def run_both(query, **opts)
  legacy = AppSchema.execute(query, **opts).to_h
  nxt = AppSchema.execute_next(query, **opts).to_h
  expect(nxt).to eq(legacy)
  nxt
end
```

結合テストは、すべてこの `run_both` で実行する。

### 差分テスト

1. 親 1〜30 件、親ごとの子 0〜50 件のデータを乱数で作る（乱数の種を固定し、失敗時に表示する）
2. first（0〜20）と after（あり・なし）を乱数で選ぶ
3. 本 Gem の結果と、親ごとに `parent.comments.order(...).limit(first)` で取った結果を比べる
4. 1 回の実行で 200 通りを試し、3 つの DB で動かす

### verify! のテスト

設計書 §11 の「設定の誤り」の各行に、1 つずつテストを書く。

## 手順 5：ベンチマークで既定の戦略を決める

設計書 §16 の「PostgreSQL での既定の戦略」を決めるための手順。

1. PostgreSQL に、親 100 件のデータを 3 種類作る。親ごとの子が 10 件、1,000 件、10 万件のもの
2. 親ごとの素朴な SQL、ウィンドウ関数版、LATERAL 版の 3 通りで、`comments(first: 10)` の解決時間を測る（各 30 回、中央値）
3. 3 通りの SQL について `EXPLAIN (ANALYZE, BUFFERS)` を取る
4. 結果を docs/benchmarks.md に表で残す（データの作り方、PostgreSQL の版、マシンの性能も書く）
5. 結果をもとに既定の戦略を決め、設計書 §16 を更新する

## 手順 6：リリースする

1. README に、使い方、対応する版の表、v0.1 の制約（last / before、through、polymorphic）を書く
2. CHANGELOG.md に変更点を書く
3. lib/graphql/nested_connections/version.rb の版を `0.1.0` にする
4. RubyGems.org で、GitHub Actions からの公開（Trusted Publishing）を設定する
5. .github/workflows/release.yml を作る

```yaml
name: Release
on: workflow_dispatch
jobs:
  push:
    runs-on: ubuntu-latest
    permissions:
      contents: write # rake release がタグを push するため
      id-token: write # Trusted Publishing に必要
    steps:
      - uses: actions/checkout@v6
      - uses: ruby/setup-ruby@v1
        with:
          ruby-version: ruby
          bundler-cache: true
      - uses: rubygems/release-gem@v1
```

6. Actions の画面から Release を実行する
7. `gem install graphql-nested_connections -v 0.1.0` で入ることを確かめる

release.yml の推奨設定は変わることがあるので、作る時点の rubygems/release-gem の README と照らし合わせる【要確認】。

## 手順 7：v0.2 に進む前に

- ベンチマークの結果で、既定の戦略を決めたか（手順 5）
- MySQL の LATERAL 版の構文を、CI で確かめたか（設計書 §7.2）
- last / before の設計を、設計書に追記したか
- has_many :through で、親のキーを補助列 `__nc_owner` で返す SQL を、スパイクで確かめたか

## 困ったとき

| 症状 | 直し方 |
|---|---|
| `resolve_batch:` のクラスメソッドが呼ばれない | スキーマに `use GraphQL::Execution::Next` があり、`execute_next` か `as_default: true` で実行しているかを確かめる。従来の実行エンジンでは、インスタンスメソッドが呼ばれる |
| バッチメソッドに first や after が来ない | ConnectionExtension がページ引数を取り除いている。フィールドに `extras: [:lookahead]` を付け、`lookahead.arguments` から読む |
| `ArgumentError: unknown keyword: :lookahead` | ConnectionExtension だけが lookahead を追加している。フィールド側の `extras` に `:lookahead` を入れる |
| `dataload` で `wrong number of arguments` | `dataload(Source, *source_args, key)` の最後の引数がキーになる。`.load` を続けて呼ばない |
| レコードの属性に `__nc_rn` が残る | `select_all` の結果から補助列を除いてから `instantiate` しているかを確かめる |
| totalCount が返らない | connection 型に `field :total_count, Integer, null: false` を定義する |
| ほかの親のカーソル位置で切れた結果が返る | `cursor_scope` が `:global` になっていないか、カーソルに親のキーが入っているかを確かめる |
| `Batching execution for ... not implemented` | 本 Gem のフィールド以外に、Execution::Next 向けの解決方法がない。graphql_migrate_execution で移行するか、`resolve_each:` などを指定する |
| MySQL で after つきの SQL が遅い | キーセット条件が展開形になっているか、索引の列の順と向きが ORDER BY と同じかを確かめる |
| 件数がページの行数と合わない | 件数の SQL にも `scope_items` と関連のスコープが入っているかを確かめる。カーソルの条件は件数に入れない |

## 記録の残し方

| 記録 | 置き場所 |
|---|---|
| 未決事項の決定 | 設計書 §16 |
| ベンチマークの結果 | docs/benchmarks.md |
| 対応する版の表 | README |
