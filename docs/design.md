# graphql-nested_connections 設計書

一覧の中にネストした connection を、親の数によらず SQL 2 本で返す graphql-ruby 用の Gem を作る。投稿一覧の各投稿について「コメントの最新 10 件」を返す、といった場面が対象である。ページ本体はウィンドウ関数で親ごとに順位を付けて 1 本で取り、件数（totalCount）は選択されたときだけ GROUP BY の 1 本で取る。実行エンジンは、graphql-ruby 2.6 で入った GraphQL::Execution::Next と従来のものの両方に対応する。前者ではバッチ解決を、後者では Dataloader を使う。

| 項目 | 内容 |
|---|---|
| 版 | 0.1（ドラフト） |
| 作成日 | 2026-12-20 |
| 状態 | 主要な前提はスパイクで検証済み。§16 の未決事項は 2026-12-20 に決定 |
| 想定読者 | この Gem を実装・レビューする開発者 |
| 関連文書 | 1_graphql-nested_connections_作業手順書.md、spikes/spike1_*.rb |

## 1. 本書の提案

設計上の主な選択と、その根拠を先にまとめる。根拠の詳細は各節にある。

| 論点 | 本書の提案 | 根拠 |
|---|---|---|
| 解決を担う部品 | Execution::Next では `resolve_batch:` のクラスメソッド、従来の実行エンジンでは Dataloader の Source | スパイクで、どちらも同じ JSON を同じ SQL 本数で返した（§3） |
| ページ引数の受け取り方 | フィールドに `extras: [:lookahead]` を付け、`lookahead.arguments` から読む | ConnectionExtension は first / after / last / before を resolver に渡す前に取り除く（§6.3） |
| resolver が返す値 | ページを取得済みの `GraphQL::Pagination::Connection` サブクラス | `populate_connection` は Connection を受け取ると、そのまま使う（§6.3） |
| SQL の形 | 既定はウィンドウ関数。PostgreSQL と MySQL では LATERAL JOIN も選べる | PostgreSQL 16 で、両方の結果が一致した（§7） |
| カーソル | 親のキーを埋め込み、ほかの親のカーソルはエラーにする | 親をまたいでカーソルの条件を適用すると、意味のずれた結果になった（§8） |
| 認可 | フィールドを `scope: false` にし、`scope_items` は SQL を組む前の Relation に適用する | 既定の ScopeExtension は、resolver が返した Connection オブジェクトに `scope_items` を適用するため（§10） |

## 2. 背景：親ごとの LIMIT を一括で取る部品がない

GraphQL のスキーマでは、`posts { comments(first: 10) { ... } }` のように、一覧の中に connection を置くことが多い。素直に実装すると、投稿 1 件ごとに `post.comments.order(...).limit(11)` が発行され、投稿が 50 件なら SQL も 50 本になる。

関連の読み込みをまとめる部品はすでにある。graphql-ruby 本体は `dataload_record` と `dataload_association` でレコードと関連のバッチ読み込みに対応した[5]。graphql-sources は、関連の読み込みのほかに、キーごとの件数をまとめて取る ActiveRecordCount と、存在確認をまとめて取る ActiveRecordExists を持つ[6]。ただし、どちらも親ごとに件数を区切る LIMIT やページングには触れていない。ActiveRecord のプリロードも同じで、activerecord 8.1.4.1 で `has_many :limited_comments, -> { order(created_at: :desc).limit(2) }` をプリロードすると、`LIMIT 2` は親ごとでなく一括読み込みの SQL 全体にかかった。投稿 3 件に対して、コメントは 1 件、1 件、0 件しか返らなかった。以前の Gem は更新が止まっている。graphql-batch を前提にした graphql-preload や、最終リリースが 2017 年の graphql-query-resolver がそうである。

状況を変えたのが、2026 年 4 月の graphql-ruby 2.6 で入った GraphQL::Execution::Next である[3]。この実行エンジンは幅優先で、同じ階層の親をまとめて解決する。`resolve_batch:` を指定したフィールドには、親オブジェクトの配列が渡る[1][2]。親の配列を受け取れるなら、親ごとの LIMIT もウィンドウ関数 1 本で書ける。GitLab でも、`resolve_batch:` と同じ形の `batch:` オプションと、DB を読むフィールドにそれを必須にする cop が提案されている[4]。

## 3. スパイクで確かめたこと

2026-12-20 に、次の環境でスパイクを動かした。コードは spikes/spike1_next_connections.rb と spikes/spike1_pg_lateral.rb にある。

| 項目 | 版 |
|---|---|
| Ruby | 3.3.6 |
| graphql | 2.6.16 |
| activerecord | 8.1.4.1 |
| DB | SQLite（sqlite3 gem 2.10.2）、PostgreSQL 16（pg gem 1.7.1） |

投稿 3 件とコメント 2〜4 件のデータに対し、`posts { comments(first: 2) { totalCount pageInfo { hasNextPage endCursor } edges { cursor node { body } } } }` を実行した。

- Execution::Next では、`comments` のバッチメソッドが投稿 3 件分で 1 回だけ呼ばれた。`lookahead.arguments` は `{first: 2}` を返し、`lookahead.selects?(:total_count)` は true だった
- SQL は 3 本だった。投稿の一覧、コメントのページ（ウィンドウ関数）、コメントの件数（GROUP BY）である。SQL の形から、投稿の数が増えてもコメントの SQL は 2 本のままになる（§7.8 の分割を除く）
- 従来の実行エンジン（`execute`）では、インスタンスメソッドから Dataloader の Source を呼ぶ形で、同じ 3 本の SQL になった。結果の JSON は Execution::Next と一致した
- 投稿 3 の `endCursor` を `after` に渡すと、同じ条件が投稿 1・2 にも適用された。投稿 3 のカーソル位置より古いコメントを、投稿 1・2 についても返してしまう。カーソルは親に結び付ける必要がある（§8）
- PostgreSQL 16 では、ウィンドウ関数版と LATERAL JOIN 版が同じ行を返した。外側の SELECT で列を明示すると、順位の補助列はレコードの属性に残らなかった
- MySQL は未検証である。作業手順書の CI で確かめる

実際に発行されたページの SQL は次のとおり（SQLite）。

```sql
SELECT "comments".* FROM (
  SELECT comments.*,
         ROW_NUMBER() OVER (PARTITION BY comments.post_id
                            ORDER BY comments.created_at DESC, comments.id DESC) AS __nc_rn
  FROM "comments" WHERE "comments"."post_id" IN (?, ?, ?)
) AS comments
WHERE (__nc_rn <= ?) ORDER BY "comments"."post_id" ASC, "__nc_rn" ASC
```

## 4. 目標と対象外

v0.1 の目標は次のとおり。

- 親の一覧の中にある connection フィールドを、親の数によらず「ページ本体 1 本、件数 1 本」で返す。件数の SQL は totalCount が選択されたときだけ発行する
- 親ごとの上位 N 件を返すリストフィールド（`top_n`）を提供する
- first / after による前方向のページングに対応する
- Execution::Next と従来の実行エンジンで、同じクエリに同じ結果を返す
- PostgreSQL、MySQL 8.0 以上、SQLite 3.25 以上で動く（ウィンドウ関数が使える版）
- graphql-ruby の connection の約束事を保つ。max_page_size と default_page_size の扱い、edges / nodes / pageInfo の形、カーソルの不透明さがこれに当たる

v0.1 では次を扱わない。

- last / before による後ろ方向のページング（v0.2）
- has_many :through と polymorphic な関連（v0.2）
- 親ごとのオフセット指定
- ActiveRecord 以外のデータ源（Sequel、外部 API など）
- 結果のキャッシュ
- 件数や存在確認だけを返すフィールド。graphql-sources の ActiveRecordCount と ActiveRecordExists で足りる[6]

## 5. 前提とする版

| 対象 | 版 | 理由 |
|---|---|---|
| Ruby | 3.3 以上（CI は 3.3、3.4、4.0） | 3.2 は 2026 年 3 月末で EOL。3.3 も 2027-03-31 に EOL 予定なので、その後の最初のマイナー版で外す |
| graphql | 2.6.2 以上 3 未満 | Execution::Next と `resolve_batch:` が 2.6 から。2.6.1 までの Next は、resolver がエラーを返すと例外になる |
| activerecord | 7.2.2 以上（CI は 7.2、8.0、8.1）。7.2.0 と 7.2.1 は複合キーの条件を入れ子の OR で作り、親が多いと Fiber の中で `SystemStackError` になる | 7.2 と 8.0 は 2026-12 時点でセキュリティ修正の期間を過ぎている。残すかは §16 で決める |
| PostgreSQL | 2026-12 時点でサポート中のメジャー版 | ウィンドウ関数と LATERAL JOIN の両方が使える |
| MySQL | 8.0 以上（CI は 8.4） | ウィンドウ関数は 8.0、LATERAL JOIN は 8.0.14 から |
| SQLite | 3.25 以上 | ウィンドウ関数が 3.25 から。sqlite3 gem 2.x が同梱する版で満たす |
| MariaDB | 対象外 | ウィンドウ関数は使えるが、LATERAL JOIN の対応状況は【要確認】 |

## 6. 構成と公開 API

### 6.1 コンポーネント

```mermaid
flowchart LR
  DSL["DSL<br/>nested_connection / top_n"] --> Field["field 定義<br/>resolve_batch + extras lookahead"]
  Next["Execution::Next<br/>バッチのクラスメソッド"] --> Loader
  Legacy["従来の実行エンジン<br/>Dataloader::Source"] --> Loader
  Loader --> Planner["Planner<br/>ページサイズ・カーソル"]
  Planner --> Query["QueryBuilder<br/>Window / Lateral / Count"]
  Query --> Conn["PreloadedConnection<br/>親ごとの Connection"]
```

| コンポーネント | 役割 |
|---|---|
| `DSL` | `nested_connection` と `top_n` のマクロ。field 定義と解決用のメソッドを生成する |
| `Config` | 関連名、並び順、ページサイズ、戦略などの設定。初回の利用時に関連を反映して検証し、結果をキャッシュする |
| `Loader` | 親の配列を受け取り、Planner と QueryBuilder を呼んで、親と同じ順の配列を返す |
| `Planner` | ページサイズを決め、カーソルを解釈する |
| `QueryBuilder` | ウィンドウ関数版・LATERAL 版のページの SQL と、件数の SQL を組み立てる |
| `PreloadedConnection` | `GraphQL::Pagination::Connection` のサブクラス[7]。取得済みのページと件数の読み込み処理を持つ |
| `CursorCodec` | カーソルの符号化と復号 |
| `Source` | 従来の実行エンジン向けの `GraphQL::Dataloader::Source` |
| `BatchSource` | Execution::Next 向けの `GraphQL::Dataloader::Source`。親の配列をキーにする |
| `ScopedSource` | `filter:` か `scope_items` のあるフィールド向け。Dataloader を共有する操作のうち、絞り込んだ後の SQL が同じものをまとめて読む |
| `Scope` | 1 つの操作が見てよい子の範囲。関連に `filter:` と `scope_items` をかけた結果 |

### 6.2 DSL

アプリ側の書き方は次のとおり。

```ruby
class Types::BaseObject < GraphQL::Schema::Object
  extend GraphQL::NestedConnections::DSL
end

class Types::CommentConnection < GraphQL::Types::Relay::BaseConnection
  edge_type(Types::CommentType.edge_type)
  field :total_count, Integer, null: false
end

class Types::PostType < Types::BaseObject
  nested_connection :comments, Types::CommentConnection,
    null: false,
    association: :comments,
    order: { created_at: :desc, id: :desc },
    max_page_size: 50

  top_n :latest_comments, [Types::CommentType],
    null: false,
    association: :comments,
    order: { created_at: :desc, id: :desc },
    limit: 3
end
```

`nested_connection` は、次の 3 つを生成する。

1. `field :comments, Types::CommentConnection, null: false, resolve_batch: :__nc_comments, extras: [:lookahead], scope: false, max_page_size: 50`
2. Execution::Next から呼ばれるクラスメソッド `self.__nc_comments(objects, context, lookahead:, page_arguments:)`
3. 従来の実行エンジンから呼ばれるインスタンスメソッド `comments(lookahead:, page_arguments:)`

`order` の最後に主キーがなければ、主キーを自動で足して並びを一意にする。totalCount を返すには、connection 型に `field :total_count` を定義する。`PreloadedConnection#total_count` がこれに応える。

`top_n` は、引数を持たないリストフィールドを生成する。件数は `limit` で固定し、ページングもカーソルも持たない。

設定の誤りは、初回の解決時に `ConfigurationError` として検出する。Zeitwerk では型の定義がモデルより先に読まれることがあるため、関連の反映はフィールドの定義時には行わない。起動直後に全フィールドを検証したいときのために、`GraphQL::NestedConnections.verify!(AppSchema)` を用意し、テストから呼べるようにする。

### 6.3 Execution::Next での解決

graphql 2.6.16 のソース[9]を読むと、Execution::Next の流れは次のようになっている。

`resolve_batch:` を指定したフィールドでは、実行エンジンが `型クラス.public_send(メソッド名, objects, context, **args)` を呼び、戻り値を親と同じ並びの配列として扱う（execution/field_resolve_step.rb）。connection のフィールドでは、その前に ConnectionExtension の `resolve` が動く。ConnectionExtension は、first / last / before / after を引数から取り除いてから resolver に渡す。元の引数は memo として保持する（schema/field/connection_extension.rb）。このため、バッチメソッドの引数にページ引数は来ない。

そこで、フィールド側で `extras: [:lookahead]` を宣言する。Execution::Next は `extras` の `:lookahead` に対応しており、`lookahead.field` からは、フィールドの max_page_size と default_page_size も読める。

Lookahead の `arguments` もページ引数を含むが、使わない。全引数を最初から変換し直すので、引数の `prepare` が 2 回呼ばれ、変換のために Dataloader の中で Dataloader がもう一度動く。AsyncDataloader では、そこで別のフィールドの読み込みを待ってしまい、並ぶはずの SQL が 2 回に分かれた。代わりに、フィールドの connection extension を継承したクラス（`Planner::PageArguments`）が、取り除かれる前のページ引数を `page_arguments:` として渡す。

バッチメソッドは、親の配列を 1 つのキーとして `BatchSource` に渡す。クエリの 2 か所に同じフィールドがあれば 1 本の SQL にまとまり、AsyncDataloader では別々のフィールドの SQL が同時に走る。100 ms かかるフィールドが 4 つあるとき、全体は 415 ms から約 110〜140 ms になった（PostgreSQL、接続 20 本）。`use GraphQL::Dataloader` のないスキーマでは Loader を直接呼ぶ。

resolver が返した値は、ConnectionExtension の後処理で `populate_connection` に渡る（pagination/connections.rb）。値が `GraphQL::Pagination::Connection` のインスタンスなら、`context`、`parent`、`first_value`、`after_value` などの空いている属性だけを埋め、そのまま使う。PreloadedConnection は、この属性を使わずに取得済みのページを返す。

```ruby
# DSL が生成するクラスメソッド（概略）
def self.__nc_comments(posts, context, lookahead:, page_arguments:)
  plan = GraphQL::NestedConnections::Planner.plan(lookahead, page_arguments, context)
  GraphQL::NestedConnections::BatchSource.load(config, posts, context, plan) # => [PreloadedConnection, PreloadedConnection, ...]（posts と同じ順）
end
```

### 6.4 従来の実行エンジンでの解決

従来の実行エンジンは `resolve_batch:` を使わず、親ごとにインスタンスメソッドを呼ぶ。生成するインスタンスメソッドは Dataloader の Source に親を 1 件ずつ渡し、Source の `fetch` が親の配列を受け取って Loader を呼ぶ。スキーマに `use GraphQL::Dataloader` が必要になる。

```ruby
# DSL が生成するインスタンスメソッド（概略）
def comments(lookahead:, page_arguments:)
  plan = GraphQL::NestedConnections::Planner.plan(lookahead, page_arguments, context)
  GraphQL::NestedConnections::Source.load_later(config, object, context, plan)
end
```

`load_later` は、`dataloader.with(Source, *source_args).request(object)` で親を登録し、結果を `GraphQL::Execution::Lazy` で返す。graphql-ruby は、登録された Source をすべて実行してから Lazy を解決する。`dataload` で待つと、親 1 件ごとにファイバーが 1 本止まる。その形では、親 1 万件でメモリが 634 MB 増えた（Lazy では 171 MB。SQLite、`nodes { id }`、各 1 回の測定、2026-12-25）。`fiber_limit` を指定したスキーマでは、その本数ずつに分かれて読み込まれ、N+1 に近い本数の SQL が出た。

Source のバッチは `source_args` の組ごとにまとまるので、設定とページ引数（first、after、totalCount の要否）が同じ親だけが 1 つのバッチになる。

## 7. SQL の組み立て

### 7.1 ウィンドウ関数版（既定）

```sql
SELECT <子テーブルの列>
FROM (
  SELECT comments.*,
         ROW_NUMBER() OVER (PARTITION BY comments.post_id
                            ORDER BY comments.created_at DESC, comments.id DESC) AS __nc_rn
  FROM comments
  WHERE comments.post_id IN (:parent_ids)
    AND <関連のスコープと scope_items の条件>
    AND <after があるときのキーセット条件>
) AS comments
WHERE __nc_rn <= :limit_plus_one
ORDER BY comments.post_id, __nc_rn
```

ページサイズより 1 件多く取り、余った 1 件の有無で hasNextPage を決める。PostgreSQL、MySQL 8.0、SQLite 3.25 で同じ構文が使える。

### 7.2 LATERAL JOIN 版（PostgreSQL）と UNION ALL 版（MySQL）

v0.2 で実装した形は、以下の当初の案と次の点が違う。

- 親のキーは `unnest` ではなく、親のテーブルから `SELECT DISTINCT posts.id ... WHERE posts.id IN (...)` で取る。キーの型を SQL に書かずに済む。親と子が別のデータベースにあるときは使えない
- MySQL では LATERAL を使わない。LATERAL の中では索引の順を使わず、親の子をすべて並べ替えるため、window と時間が変わらなかった（docs/benchmarks.md）。親ごとの `SELECT ... WHERE post_id = 1 ORDER BY ... LIMIT 11` を `UNION ALL` でつなぐ
- SQLite には LATERAL がないので、MySQL と同じく `UNION ALL` でつなぐ。SQLite は `UNION ALL` の項をかっこで囲めないため、各項を `SELECT * FROM (...)` にする。つなげるのは 500 項までなので、親を 500 件ずつに分ける。gem を通した時間の中央値は次のとおり（SQLite 3.54.1、1 ページ 10 件、2026-12-24。その後 union は速くなった。docs/benchmarks.md を参照）

  | 親 × 子 | window | union |
  |---|---|---|
  | 100 × 10 | 14 ms | 18 ms |
  | 500 × 10 | 68 ms | 94 ms |
  | 100 × 1,000 | 68 ms | 17 ms |
  | 5 × 100,000 | 379 ms | 1.2 ms |
  | 1 × 100,000 の 50,000 件目の後 | 39 ms | 0.6 ms |

- has_many :through では、どちらも親の子をすべて読むことになるので、`:auto` はウィンドウ関数版を使う。ほかの形も PostgreSQL 14 で生の SQL を交互に 9 回ずつ測ったが、採用しなかった（子の表は 10 万行、ms、中央値、2026-12-24）。LATERAL は、子の多い親では速いが、子の少ない親が並ぶよくある形で大きく遅くなった（原因の実行計画は見ていない）

  | 親 × 子 | 今の形 | 主キーだけで順位を付けてから本体を読む | LATERAL（中間表を DISTINCT） | LATERAL（EXISTS） |
  |---|---|---|---|---|
  | 100 × 20 | 7.6 | 28.6 | 655 | 3,441 |
  | 40 × 1,000 | 64.6 | 39.6 | 255 | 26.9 |
  | 2 × 50,000 | 115 | 107 | 29.2 | 0.4 |

当初の案：

```sql
SELECT c.*, parent.id AS __nc_owner
FROM unnest(ARRAY[:parent_ids]::bigint[]) WITH ORDINALITY AS parent(id, ord)
CROSS JOIN LATERAL (
  SELECT comments.* FROM comments
  WHERE comments.post_id = parent.id
    AND <スコープとキーセット条件>
  ORDER BY comments.created_at DESC, comments.id DESC
  LIMIT :limit_plus_one
) c
ORDER BY parent.ord
```

上の SQL は PostgreSQL 版である。MySQL では `unnest` の代わりに `JSON_TABLE` で親の ID を並べる。MySQL 8.4 で、次の形が親ごとに LIMIT 件を返し、親の並び順も保つことを確かめた（2026-12-20）。実行計画では、親ごとに索引で子を引いていた（Covering index lookup）。

```sql
SELECT c.*, parent.id AS __nc_owner
FROM JSON_TABLE(:parent_ids_json, '$[*]' COLUMNS (ord FOR ORDINALITY, id BIGINT PATH '$')) AS parent
CROSS JOIN LATERAL (
  SELECT comments.* FROM comments
  WHERE comments.post_id = parent.id
    AND <スコープとキーセット条件>
  ORDER BY comments.created_at DESC, comments.id DESC
  LIMIT :limit_plus_one
) AS c
ORDER BY parent.ord, c.created_at DESC, c.id DESC
```

数行のデータでは、索引の降順を使わずに `Sort ... limit input to 2 row(s) per chunk` が残った。子の多いデータでの実行計画は、v0.2 で LATERAL 版を実装するときにベンチマークで確かめる。

### 7.3 2 つの戦略の使い分け

| 観点 | ウィンドウ関数版 | LATERAL JOIN 版 |
|---|---|---|
| 対応 DB | PostgreSQL、MySQL 8.0、SQLite 3.25 | PostgreSQL、MySQL 8.0.14 |
| 読む行数 | 対象の親に属する子をすべて読み、順位を付けてから絞る | 親ごとに、索引の先頭から LIMIT 件だけ読む |
| 向く場面 | 親 1 件あたりの子が少ない、または DB を問わず動かしたい | 親 1 件あたりの子が多い（数千件以上） |

PostgreSQL 16 の実行計画では、ウィンドウ関数版の WindowAgg に `Run Condition: (row_number() OVER (?) <= 3)` が付き、順位の計算を早めに打ち切っていた。それでも、索引から子の行を読む範囲は親に属するすべての行になる（Bitmap Heap Scan）。LATERAL 版は親ごとに LIMIT で止まる。既定の戦略は、作業手順書のベンチマークの結果を見て決める（§16）。

設定では `strategy:` に `:auto`（既定）、`:window`、`:lateral`、`:union` を選べる。`:auto` は、外部キーで始まる索引があれば、PostgreSQL で LATERAL、MySQL と SQLite で UNION ALL を使う。それ以外ではウィンドウ関数を使う。索引がないと、親ごとの `LIMIT` は親の数だけ子テーブル全体を読むためである。

### 7.4 索引

子テーブルに、外部キー、並び順の列、主キーの順で複合索引があると、どちらの戦略でも索引だけで範囲を絞れる。

```ruby
add_index :comments, [:post_id, :created_at, :id], order: { created_at: :desc, id: :desc }
```

`verify!` は索引の有無を調べ、なければ警告を出す。エラーにはしない。並び順の向きが索引と同じか、すべて逆でなければ、索引がないものとして扱う。向きが合わないと、索引の順だけでは並べられないためである。親 100 件に子が 2,000 件ずつの表で、`at DESC, id ASC` の並びを `(at, id)` の索引と、向きの合う索引で交互に 32 回ずつ読んだ中央値は次のとおり（2026-12-24）。PostgreSQL は `at` が同じ行だけを並べ替えるので、同じ値が多いときに限って遅い。MySQL は親の子をすべて並べ替える。

| | 向きが合わない索引 | 向きの合う索引 |
|---|---|---|
| PostgreSQL、`at` が 1,000 種類 | 17.5 ms | 16.0 ms |
| PostgreSQL、`at` が 3 種類 | 38.8 ms | 14.6 ms |
| MySQL、`at` が 1,000 種類 | 170 ms | 37 ms |

条件付きの索引（`WHERE closed_at IS NULL` など）は、条件に出てくる列を関連のスコープも条件に使うときだけ数える。使えない索引を当てにして LATERAL を選ぶと、親の数だけ子テーブル全体を読む。同じ表で読んだブロックは、window の 3,952 に対して 395,201 だった。

### 7.5 件数の SQL

```sql
SELECT comments.post_id, COUNT(*) FROM comments
WHERE comments.post_id IN (:parent_ids) AND <スコープの条件>
GROUP BY comments.post_id
```

件数にはカーソルの条件を入れず、条件に合うすべての子を数える。ページと件数は `Batch` が持ち、どちらも最初に必要になった時点でバッチ全体の分を 1 度だけ読む。lookahead で選択されていれば、フィールドの解決時に読む。

- totalCount だけが選択されていれば、ページの SQL は発行しない
- カーソルがなく、子がすべてページに収まった親の件数は、ページの行数から分かる。件数の SQL は、収まらなかった親だけを対象にする。そのような親がなければ発行しない

### 7.6 レコードの生成

ページの SQL は `connection.select_all` で実行し、`klass.instantiate` でレコードを作る。この方法なら、親ごとの振り分けに使った補助列（`__nc_rn`、`__nc_owner`）を読み取ったあとで捨てられ、レコードの属性に残らない。スパイクでは外側の SELECT で列を明示して同じ効果を確かめた。v0.2 の has_many :through では、親のキーが子テーブルの列にないため、補助列 `__nc_owner` で親を返す必要がある。両方を同じ処理で扱えるので、v0.1 から select_all を使う。

### 7.7 キーセット条件

`after` のカーソルは、並び順の列の値と主キーを持つ（§8）。行値の比較 `(created_at, id) < (?, ?)` は DB によって索引の使われ方が違うため、MySQL と `:window` では、展開した形で書く。

```sql
-- ORDER BY created_at DESC, id DESC のとき
comments.created_at <= :created_at
AND (comments.created_at < :created_at
     OR (comments.created_at = :created_at AND comments.id < :id))
```

1 行目は 2 行目以降から導けるが、索引の走査をカーソルの近くから始めるために要る（docs/benchmarks.md）。

この形では、走査は並び順の最初の列がカーソルと同じ値である最初の行から始まる。`rank` のように同じ値の行が多い列では、カーソルより前の行を何万行も読み捨てる。MySQL はこの条件をカーソルの位置から始まる範囲に直すので、そのまま使う（docs/benchmarks.md）。PostgreSQL と SQLite の `:lateral`、`:union`、`KeysetConnection` は、カーソルの位置から始まる条件を使う。

- PostgreSQL で、向きがすべて同じで、2 列目以降に NULL が入らなければ、行値の比較にする。SQLite は行値の比較の最初の列しか索引で探さないので、使わない。
- 並び順の列が続いて入っている索引が無ければ、分けない。分けた条件ごとに、すべての子を読んで並べ替えるためである。主キーは同順位の行を並べるだけなので、索引に無くてもよい。`KeysetConnection` はリクエストごとに調べるので、Active Record のスキーマキャッシュから読む。Active Record は、PostgreSQL の一時表の索引と、SQLite で生の SQL から作った索引の `DESC` を報告しない。
- SQLite の `has_many :through` では分けない。分けた条件ごとに中間テーブルの行を集め直し、かえって遅くなる（docs/benchmarks.md）。
- それ以外は、最初の列がカーソルと同じ値の行と、その先の値の行に分け、1 ページずつ読んでつなぐ。同じ値の行の中では、残りの列に同じ規則を使う。
- NULL が値の後ろに来る並びでは、NULL の行も分けて読む。

昇順と降順の混在も同じ規則で展開できる。並び順の列に NULL が入ると、NULL との比較は真にも偽にもならず、キーセットの条件で行が漏れる。このため、NULL になりうる列では、NULL が値の後ろに来る並びなら「または NULL」を条件に足し、前に来る並びならカーソルの値が NULL のときに「NULL でない」を条件にする。NULL の位置はデータベースの既定に従い、`:desc_nulls_last` などで指定もできる。指定が既定と同じ位置なら、ふつうの `:desc` として扱う。既定の並びの索引をそのまま使えるようにするためである。

親のない一覧には `KeysetConnection` が同じ条件を使う。graphql-ruby の `connections.add` で登録し、並び順はリレーションの `order_values` から読み取る。表と並び順だけに関わる部分は `OrderedTable` にあり、`Target` はそれに親とのつながりを足したものである。条件を分けて読むときは、`UNION ALL` にせず、カーソルに近いほうから、足りない行だけを次の SQL で読む。リレーションの `joins` や `includes` をそのまま使えるからである。カーソルの版の名前には並び順の CRC-32 を入れ、別の並び順のカーソルを断る。読み込み済みの関連では、最初のページをその行から切る。次のページは SQL で読むので、同順位の行は SQL と同じ主キーの順に並べ直す。文字列は照合順序によって Ruby と同順位の判定が変わるため、対象にしない。

### 7.8 親の数が多いとき

`IN (...)` に並べる親の ID は、既定で 1,000 件ごとに分けて SQL を発行する（`max_parents_per_query`）。分けた場合も、件数の SQL は同じ単位で分ける。

## 8. カーソルは親に結び付ける

カーソルには、次の値をこの順に並べた JSON の配列を使う。

- 版を示す文字列（`"nc1"`）
- 親のキー
- 並び順の列の値
- 主キー

この配列を、スキーマの `cursor_encoder` で符号化する。`cursor_encoder` の既定は Base64 で、アプリが独自の符号化（暗号化など）に差し替えていれば、それに従う。graphql-ruby の connection も同じ `cursor_encoder` を使う。

```ruby
json = JSON.dump(["nc1", post_id, "2026-01-01T00:02:00.000000Z", 8])
cursor = context.schema.cursor_encoder.encode(json, nonce: true)
```

時刻の値は、列の精度を落とさないように、列の型の `serialize` で変換してから文字列にする。スパイク（SQLite）では、マイクロ秒までの値を入れたカーソルで次のページを正しく取れた。PostgreSQL 14 と MySQL 8.4 でも、マイクロ秒の値（`2026-01-01 00:02:00.123456`）がキーセット条件にそのまま入り、次のページを正しく取れることをテストで確かめた。MySQL の datetime は精度の既定が秒単位なので、列の型で変換せずに文字列にすると、比較の結果がずれる。

スパイクで見たとおり、同じ `after` の条件を全部の親に適用すると、ほかの親のカーソル位置で切った結果になる。Relay の connection では、ネストした一覧の続きを取るときは `node(id:)` などで親を 1 件に絞って取るのが普通である。そこで既定（`cursor_scope: :parent`）では、カーソルの親のキーと一致する親にだけキーセット条件を適用し、一致しない親には `GraphQL::ExecutionError` を返す。`resolve_batch:` は親ごとの値として ExecutionError を返せるので、エラーは該当する親の位置にだけ出る。親を区別せずに適用する挙動が欲しい場合のために、`cursor_scope: :global` も用意する。

形式が不正なカーソルと版の違うカーソルも、ExecutionError（`Invalid cursor`）にする。カーソルには署名を付けない。中身は並び順の列の値で、クライアントが受け取るデータに含まれる情報と同じ範囲に収まるためである。

## 9. ページサイズの決め方

graphql-ruby の connection と同じ規則にする。

| 状況 | ページサイズ |
|---|---|
| first を指定 | first と max_page_size の小さいほう |
| first を省略 | default_page_size。未設定なら max_page_size |
| default_page_size も max_page_size もない | ConfigurationError（上限のない一括読み込みを防ぐため。graphql-ruby の connection は、この場合すべての行を返す） |
| first が 0 | 空のページ。hasNextPage は子が 1 件以上あれば true |
| first が負 | 0 として扱う。graphql-ruby の connection も負の値を 0 に丸める（pagination/connection.rb の `limit_pagination_argument`）。Relay の connection 仕様は first が 0 未満ならエラーにすると定めるが[8]、親が 1 件のときの connection と結果をそろえることを優先する |
| last を指定 | last と max_page_size の小さいほう。first がなければ、並びを逆にして last + 1 件を取る |
| first と last を両方指定 | first で切ってから、その末尾の last 件。graphql-ruby の RelationConnection は、行が first より少ないときに末尾の行を落とすが、Relay の仕様に合わせて落とさない |
| before だけを指定 | first を省略したときと同じ件数を、先頭から before の手前まで |

max_page_size と default_page_size は、フィールドの設定があればそれを、なければスキーマの `default_max_page_size` と `default_page_size` を使う。フィールドの設定は `lookahead.field.has_max_page_size?` と `max_page_size` で読む。

hasPreviousPage は、after が指定されていれば true とする。after のカーソルが指す行は前のページにあるので、その前にも行があると言えるためである。after がなければ、last で切り落とした行があるときだけ true になる。hasNextPage はこれを裏返した規則で、before が指定されていれば true、なければ first で切り落とした行があるときだけ true になる。

## 10. 認可

graphql-ruby は、リストと connection のフィールドに既定で ScopeExtension を付け、resolver の戻り値に、返す型の `scope_items` を適用する。本 Gem の resolver は Connection オブジェクトを返す。アプリが `scope_items` の中で `where` などの Relation のメソッドを呼んでいると、それを Connection に対して呼ぶことになり、エラーになる。

そこで、生成するフィールドは `scope: false` にして ScopeExtension を外す。スパイクでも、`scope: false` にするとフィールドの拡張は ConnectionExtension だけになった。代わりに、ページの SQL を組む前の Relation（`Comment.where(post_id: ids)` に関連のスコープを加えたもの）に `Types::CommentType.scope_items(relation, context)` を適用する。`scope_items` が Relation 以外を返した場合は ConfigurationError にする。

ノード 1 件ごとの `authorized?` は、graphql-ruby がこれまでどおり呼ぶ。`scope_items` による絞り込みと二重になるが、許可しすぎる方向には働かない。

関連のスコープのうち、引数を取るもの（`has_many :comments, ->(post) { ... }` のように親に依存するもの）は、親ごとに条件が変わるため一括の SQL にできない。`verify!` で ConfigurationError にする。

## 11. エラー処理

| 状況 | 扱い |
|---|---|
| 関連がない、has_many 以外（v0.1）、親に依存するスコープ | ConfigurationError（`verify!` または初回の解決時） |
| 親が ActiveRecord のレコードでない | ConfigurationError |
| カーソルの形式が不正、版が違う | 該当する親に ExecutionError |
| カーソルの親が一致しない（`cursor_scope: :parent`） | 該当する親に ExecutionError |
| 関連のスコープか scope_items に limit か offset がある | ConfigurationError（すべての親をまとめて切ってしまうため） |
| DB のエラー | 捕捉せずにそのまま送出し、アプリの `rescue_from` に任せる |

## 12. 計測

ActiveRecord が依存に含む ActiveSupport::Notifications で、バッチ 1 回ごとにイベント `load.graphql_nested_connections` を発行する。ペイロードには次の値を入れる。

- フィールド名（`Post.comments`）
- 親の件数
- 取得した行数
- 戦略
- 件数の SQL を発行したかどうか

SQL の本数を数えるテストもこのイベントを使う。

## 13. テスト方針

- 単体テスト：Planner のページサイズ規則、CursorCodec の往復、QueryBuilder が DB ごとに組み立てる SQL（`to_sql` の文字列を固定して比べる）
- 結合テスト：同じスキーマとクエリを `execute` と `execute_next` の両方で実行し、JSON が一致することと、SQL の本数を確かめる
- 差分テスト：乱数でデータと first / after を作り、本 Gem の結果を、親ごとに `post.comments.order(...).limit(n)` で取った結果と比べる。全アダプタで動かす
- CI の行列：Ruby（3.3、3.4、4.0）× activerecord（7.2、8.0、8.1）× DB（SQLite、PostgreSQL、MySQL）。graphql は最新の 2.6 系に加え、main ブランチを週 1 回動かす
- ベンチマーク：PostgreSQL で、親 100 件に対し子が 10 件、1,000 件、10 万件の偏ったデータを作り、親ごとの素朴な SQL、ウィンドウ関数版、LATERAL 版を比べる

## 14. リリース計画

| 版 | 内容 | 完了の条件 |
|---|---|---|
| v0.1 | has_many（直接）、first / after、totalCount、`top_n`、ウィンドウ関数版、両方の実行エンジン、`verify!` | 差分テストと CI の行列がすべて通る。README に制約を書く |
| v0.2 | last / before、has_many :through、polymorphic、LATERAL 版と `:auto`、索引の警告 | ベンチマークの結果を README に載せ、既定の戦略を決める |
| v0.3 | 複合主キー、親ごとに SQL を発行する connection を見つける RuboCop の cop（どちらも 2026-12-23 に実装） | 利用者からの要望を見て範囲を決める |

## 15. リスクと対策

| リスク | 影響 | 対策 |
|---|---|---|
| Execution::Next の API が変わる。移行ガイドの見出しには Experimental と書かれている[2] | `resolve_batch:` の呼び出し方や ConnectionExtension の扱いが変わると動かなくなる | graphql の main ブランチを CI で定期的に動かす。依存の上限を `< 3` にとどめる |
| `populate_connection` の挙動に依存している | Connection の扱いが変わると、ページ引数の上書きなどで結果がずれる | 結合テストで固定する。代わりの方式として、`connection: false` にしてページ引数を自前で定義する案を用意しておく |
| DB ごとの SQL の差 | MySQL の LATERAL 版の構文、MariaDB の対応 | CI の行列で確かめる。MariaDB は対象外と明記する |
| ウィンドウ関数版が、子の多い親で遅い | 1 本の SQL でも、読む行数が多い | LATERAL 版を選べるようにし、ベンチマークで既定を決める |
| graphql-ruby 本体が同じ機能を持つ | Gem の存在理由が薄れる | 本体の変更を追い、取り込まれるなら upstream への提案に切り替える |

## 16. 未決事項

| 論点 | 選択肢 | 本書の推奨 | 決める時期 | 決定（2026-12-20） |
|---|---|---|---|---|
| Gem 名と名前空間 | `graphql-nested_connections` / `GraphQL::NestedConnections`、ほか | 推奨どおり。2026-12-20 時点で RubyGems に同名の Gem はない | 手順 0 の前 | 推奨どおり。Bundler 4.1.1 が生成した `Graphql` を `GraphQL` に直した |
| activerecord の下限 | 7.2 / 8.0 / 8.1 | 7.2 で始め、v1.0 でサポート期間外の版を外す | v0.1 の前 | 推奨どおり `>= 7.2`。7.2.4、8.0.5.2、8.1.4.1 で全テストが通った（SQLite と PostgreSQL、Ruby 3.3.12 と 4.0.10） |
| カーソルの既定 | `:parent`（親に結び付ける） / `:global` | `:parent` | v0.1 の前 | 推奨どおり `:parent` |
| PostgreSQL での既定の戦略 | ウィンドウ関数 / LATERAL / `:auto` | ベンチマークの結果で決める | v0.2 | LATERAL。親 100 件で、子が親ごとに 1,000 件のとき中央値はウィンドウ関数 121 ms、LATERAL 7 ms、10 万件のとき 42 秒と 25 ms だった。10 件では差がばらつきの範囲に収まった（docs/benchmarks.md）。v0.2 で実装した。既定は `:auto`（§7.3） |
| `top_n` の件数 | 設定で固定 / 引数で指定 | v0.1 は設定で固定 | v0.1 の前 | 推奨どおり `limit:` で固定 |
| `connection: false` 方式への切り替え条件 | — | graphql の main で結合テストが失敗したら検討する | 随時 | 推奨どおり。週次のワークフロー（.github/workflows/upstream_main.yml）で検知する |

## 17. 参考資料

1. GraphQL-Ruby, Execution::Next: https://graphql-ruby.org/guides/execution/next_md.html
2. GraphQL-Ruby, Execution::Next の移行ガイド: https://graphql-ruby.org/guides/execution/migration_md.html
3. GraphQL-Ruby Newsletter, GraphQL-Ruby 2.6 has a new, faster execution system（2026-04-28）: https://buttondown.com/graphql-ruby/archive/graphql-ruby-26-has-a-new-faster-execution-system/
4. GitLab, Add a `batch:` option to GraphQL fields and a cop that requires it for fields that hit the database: https://gitlab.com/gitlab-org/gitlab/-/work_items/629104
5. GraphQL::Schema::Member::HasDataloader（dataload_association など）: https://www.rubydoc.info/gems/graphql/GraphQL/Schema/Member/HasDataloader
6. graphql-sources: https://socket.dev/rubygems/package/graphql-sources
7. GraphQL-Ruby, Custom Connections: https://graphql-ruby.org/pagination/custom_connections
8. Relay, GraphQL Cursor Connections Specification: https://relay.dev/graphql/connections.htm
9. graphql 2.6.16 のソース：lib/graphql/execution/field_resolve_step.rb、lib/graphql/schema/field/connection_extension.rb、lib/graphql/pagination/connections.rb

## 付録 A：スパイクの PreloadedConnection

```ruby
class PreloadedConnection < GraphQL::Pagination::Connection
  def initialize(nodes:, has_next_page:, counts:, parent_key:, **rest)
    super(nil, **rest)
    @preloaded_nodes = nodes
    @preloaded_has_next_page = has_next_page
    @counts = counts # バッチ全体で共有する、件数の遅延読み込み
    @parent_key = parent_key
  end

  def nodes = @preloaded_nodes
  def has_next_page = @preloaded_has_next_page
  def has_previous_page = false # 本設計では after の有無で決める（§9）

  def cursor_for(item)
    Base64.urlsafe_encode64(JSON.dump([item.created_at.utc.iso8601(6), item.id]), padding: false)
  end

  def total_count = @counts.call.fetch(@parent_key, 0)
end
```

スパイクのカーソルには、まだ親のキーと版の文字列を入れていない。本設計では §8 の形にする。

## 付録 B：v0.2 に向けて確かめたこと（2026-12-20）

この付録の 2 つの機能は、2026-12-23 に実装した。has_many :through は、下のように中間テーブルを直接結合する形ではなく、`SELECT DISTINCT 親のキー, 子のキー FROM 中間テーブル` を子テーブルに結合する形にした。同じ親と子を結ぶ行が中間テーブルに複数あっても、子はページに 1 度だけ現れ、カーソルの並びが一意になる。親子が同じテーブルの関連でも、別名の衝突が起きない。

作業手順書の手順 7 のうち、手元で確かめられたものを記録する。

### has_many :through と補助列 `__nc_owner`

`Post has_many :tags, through: :taggings` の形で、親のキーを中間テーブルから補助列として返すウィンドウ関数版を、SQLite（sqlite3 gem 2.10.2）と PostgreSQL 14.25 で動かした。

```sql
SELECT tags.* FROM (
  SELECT tags.*, taggings.post_id AS __nc_owner,
         ROW_NUMBER() OVER (PARTITION BY taggings.post_id ORDER BY tags.name DESC, tags.id DESC) AS __nc_rn
  FROM tags INNER JOIN taggings ON taggings.tag_id = tags.id
  WHERE taggings.post_id IN (:parent_ids)
) AS tags
WHERE __nc_rn <= :limit_plus_one
ORDER BY __nc_owner, __nc_rn
```

`select_all` の結果から `__nc_owner` で親に振り分け、`__nc_owner` と `__nc_rn` を除いてから `instantiate` した。両方の DB で、結果は親ごとに `post.tags.order(...).limit(n)` で取ったものと一致し、補助列はレコードの属性に残らなかった。複数の親に属するタグは、親ごとに別のレコードとして返った。v0.1 の `Loader.load_page` は `__nc_rn` を同じ方法で除いているので、`__nc_owner` を足せば同じ処理で扱える。

### last / before の設計案

v0.1 の部品をそのまま使う案である。この案のとおり実装し、graphql-ruby の connection との差分テストで確かめた。

- before のカーソルは after と同じ形式で、キーセットの条件の向きだけを逆にする（降順の列なら `>`）
- ページの SQL は ROW_NUMBER の ORDER BY の向きをすべて逆にして `last + 1` 件取り、Ruby 側で並びを戻す
- hasPreviousPage は余った 1 件の有無で、hasNextPage は before の有無で決める（§9 の after の規則を裏返したもの）
- first と last を同時に指定したときは、graphql-ruby の connection と同じく first で切ってから last で切る。この場合は SQL で first + 1 件取り、Ruby 側で末尾の last 件を返す

### 確かめられなかったこと

- MySQL の LATERAL 版の構文（§7.2）。手元に MySQL がなく、Docker のイメージも取得できなかった。CI の行列で確かめる
