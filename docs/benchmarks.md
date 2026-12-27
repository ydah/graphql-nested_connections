# ベンチマーク：ネストした connection の読み込み方

## 同じ値の行が多い並び順の深いページ（2026-12-27）

PostgreSQL のカーソルの条件を、行値の比較か、同じ値の行とその先の行に分けた条件に変えた（docs/design.md §7.7）。以前の条件では、並び順の最初の列がカーソルと同じ値の行を、先頭から読み捨てていた。

| 並び順、親の数、戦略 | 変更前 | 変更後 |
|---|---:|---:|
| `created_at desc`、1、`:lateral` | 1.16（0.87〜2.81） | 0.98（0.85〜5.21） |
| `created_at desc`、10、`:lateral` | 2.92（2.39〜5.43） | 2.77（2.44〜5.87） |
| `rank asc, created_at desc`、1、`:lateral` | 4.11（3.33〜9.54） | 1.10（1.08〜3.25） |
| `rank asc, created_at desc`、10、`:lateral` | 23.48（22.45〜58.31） | 3.66（3.31〜8.29） |
| `rank asc, created_at desc`、10、`:union` | 26.15（22.01〜69.03） | 4.40（3.94〜9.87） |
| `score asc`（NULL あり）、10、`:lateral` | 20.64（19.21〜55.37） | 2.80（2.41〜8.08） |
| `score asc`（NULL あり）、10、`:union` | 21.21（19.24〜26.88） | 3.20（2.75〜8.47） |

単位は ms。`schema.execute` で `first: 20, after:` のページを読む時間で、各回 5 度の中央値を、変更前と変更後で交互に 5 回ずつ測った中央値（最小〜最大）。子は 50 万行（10 × 50,000）、カーソルは 25,001 行目、`rank` は 3 種類、`score` は 13 種類の値と NULL。どの並び順にも合う索引がある。PostgreSQL 14、ロードアベレージは 8 前後（12 コア）。`before` も含む 24 通りすべてで結果は一致した。

SQLite 3.54.1 でも、同じ値の行とその先の行に分けた。測り方と表は上と同じで、戦略は `:union`。12 通りすべてで結果は一致した。

| 並び順、親の数 | 変更前 | 変更後 |
|---|---:|---:|
| `created_at desc`、1 | 0.99（0.77〜1.12） | 1.10（0.83〜1.20） |
| `created_at desc`、10 | 2.63（2.49〜2.97） | 2.94（2.82〜3.12） |
| `created_at desc`、10、`before` | 2.61（2.45〜2.96） | 3.40（3.18〜3.72） |
| `rank asc, created_at desc`、1 | 1.47（1.36〜1.48） | 0.87（0.83〜1.20） |
| `rank asc, created_at desc`、10 | 9.07（8.75〜9.26） | 3.69（3.44〜3.91） |
| `score asc`（NULL あり）、10、`before` | 9.01（8.96〜9.29） | 3.20（3.05〜3.67） |

同じ値の行が無い並びでは、SQL が増える分だけ遅くなる。読み捨てる行は表とともに増えるので、それを無くすほうを取った。

`has_many :through` の `:union` では、`after` のページが次のように変わった。SQLite だけ、以前の条件のままにした。親 10 件に 2 万行ずつ、カーソルは 10,001 行目、測り方は上と同じ。

| 並び順 | DB | 以前の条件 | 分けた条件 |
|---|---|---:|---:|
| `created_at desc` | PostgreSQL 14 | 4.25（3.91〜6.06） | 4.10（4.00〜7.18） |
| `rank asc, created_at desc` | PostgreSQL 14 | 26.75（25.88〜42.73） | 6.80（6.61〜10.98） |
| `created_at desc` | SQLite 3.54.1 | 57.84（54.85〜60.09） | 79.11（73.78〜79.81） |
| `rank asc, created_at desc` | SQLite 3.54.1 | 52.34（48.47〜55.14） | 122.15（112.77〜122.86） |

並び順の索引が無く、外部キーの索引だけの表では、分けると親の子を条件ごとに並べ替えて遅くなった。そのため、並び順の索引があるときだけ分ける。子 5 万行、親 10 件、`rank asc, created_at desc` の `after` で、測り方は上と同じ。

| DB | 以前の条件 | 常に分ける | 索引があるときだけ分ける |
|---|---:|---:|---:|
| PostgreSQL 14、`:lateral` | 6.97（6.45〜7.83） | 11.46（10.30〜11.77） | 8.57（6.86〜9.39） |
| SQLite 3.54.1、`:union` | 11.09（10.88〜11.78） | 22.35（21.63〜23.07） | 11.19（10.96〜11.32） |

右の列は別の回の測定で、そのときの以前の条件は PostgreSQL が 8.12（6.95〜10.69）、SQLite が 11.11（10.75〜11.31）だった。

MySQL 8.4 の SQL は変えていない。`w >= 1 AND (w > 1 OR w = 1 AND id > 100001)` を `(w = 1 AND 100001 < id) OR (1 < w)` という範囲に直し、21 行だけを読む（EXPLAIN ANALYZE と `Handler_read%`、20 万行、`w` は 3 種類）。CI のマシンで生の SQL を 7 回ずつ測った中央値は 0.55 ms で、分けた形は 6.46 ms だった。NULL が後ろに来る並びでは 0.59 ms と 26.18 ms で、分けると NULL の行をすべて並べ替える。

ただし、親のキーを含まない `(w, id)` の索引もある表では、親で絞る条件にそちらを選び、10 万行を読んだ（66 ms）。`(親のキー, w, id)` の索引だけなら起きない（推測。片方だけの表では測っていない）。

## `:window` で主キーだけに順位を付ける案（2026-12-26、見送り）

`:window` は子の全列を並べ替える。主キーだけに順位を付け、残った行だけを子の表から読み直す形を試した。どの条件でも結果は一致した。

| PostgreSQL 14.25、`has_many :through` の条件 | 変更前 | 主キーで結合 | `LATERAL (… LIMIT 1)` |
|---|---:|---:|---:|
| 子の表 100 万行、100 × 1,000、本文 200 バイト | 367（218〜484） | 388（289〜498） | 294（257〜428） |
| 子の表 100 万行、20 × 20,000、本文 200 バイト | 834（671〜1122） | 1388（780〜3707） | 888（640〜1766） |
| 子の表 10 万行、100 × 1,000、本文 1,000 バイト | 352（286〜1013） | 133（123〜263） | 138（116〜170） |
| 子の表 2 万行、500 × 10、本文 1,000 バイト | 39.1（36.4〜46.7） | 40.3（35.9〜50.3） | 35.5（32.0〜39.1） |

単位は ms で、7 回の中央値（最小〜最大）。1 ページ 10 件を `Loader.call` で解決する時間を、同じプロセスで交互に測った。ロードアベレージは 15〜20（12 コア）。

- 結合する形は、子の表が大きいと遅くなることがある。別の回では、100 万行の 100 × 1,000 で 322 ms が 505 ms になった。PostgreSQL が残る行数を多く見積もり、表を広く読む計画を選ぶためと考える（推測。EXPLAIN は取っていない）。
- `LATERAL` の形は遅くならないが、はっきり速いのは 1 行が 1,000 バイト前後のときだけである。2 KB を超える本文は PostgreSQL が別の場所に置くので、もともと並べ替えに入らない。
- SQLite では速くなった。生の SQL で、本文 500 バイト、100 × 1,000 が 254 ms から 64 ms になった（5 回の中央値。子の表は 1,000 行）。

DB ごとに別の形が必要になり、効く条件も狭いので、採用しなかった。

## `has_many :through` の `:union`（2026-12-25）

`:union` は、中間テーブルの行を `DISTINCT` で取り出してから子と結合していた。この形では、データベースは親の子をすべて読む。`WHERE 子の id IN (親の中間テーブルの行)` に変え、子を並び順の索引で読んで 1 ページで止まる計画も選べるようにした。

| DB | 子/親 | window | union（変更前） | union（変更後） |
|---|---:|---:|---:|---:|
| PostgreSQL 14.25 | 20 | 3.5 | 3.8 | 4.4 |
| PostgreSQL 14.25 | 1,000 | 22.5 | 56.4 | 15.5 |
| PostgreSQL 14.25 | 20,000 | 255 | 277 | 5.7 |
| MySQL 8.4（CI） | 20 | 9.8 | 10.5 | 10.1 |
| MySQL 8.4（CI） | 1,000 | 48.6 | 38.3 | 36.5 |
| MySQL 8.4（CI） | 20,000 | 940 | 520 | 11.6 |
| SQLite 3.54.1 | 20 | 3.0 | 3.3 | 3.2 |
| SQLite 3.54.1 | 1,000 | 19.7 | 11.1 | 11.4 |
| SQLite 3.54.1 | 20,000 | 281 | 52.7 | 75.4 |

単位は ms で、6 回の最小。親は 20 件、子のテーブルは 10 万行で、親ごとに無作為に選んだ子を結んだ。中間テーブルには `(親, 子)` の一意の索引、子には並び順の `(score DESC, id DESC)` の索引がある。1 ページ 10 件を `Schema.execute` で解決する時間である。ロードアベレージは 6〜24（12 コア）。

`:auto` は `:window` のままにした。次の条件では、PostgreSQL の `:union` が大きく遅くなり、Gem からはデータの偏りが見えないためである。

| PostgreSQL 14.25 の条件 | 子/親 | window | union（変更後） |
|---|---:|---:|---:|
| 親の子がすべて並び順の最後の 2 万行にある | 1,000 | 21.4 | 799 |
| 同上 | 10,000 | 155 | 909 |
| 並び順の索引がない | 1,000 | 22.6 | 82.0 |
| 親が 500 件 | 3 | 47.6 | 68.7 |

## `:union` の SQL の組み立て（2026-12-25）

`:union` は、親ごとの SQL を Active Record で 1 つずつ組み立てていた。これが親 1 件あたり約 50 µs かかり、SQLite では読み込み時間の半分を占めていた。親ごとに違うのはキーの値だけなので、目印を入れた SQL を 1 回だけ組み立て、値を差し替えるようにした。組み立ては親 1 件あたり 2 µs 未満になった。

| DB | 親 × 子 | window | union（変更前） | union（変更後） |
|---|---|---:|---:|---:|
| SQLite 3.54.1 | 100 × 10 | 5.0（4.6〜10.7） | 10.4（8.4〜21.2） | 6.4（5.3〜13.2） |
| SQLite 3.54.1 | 500 × 10 | 25.3（23.2〜36.2） | 55.9（52.0〜73.2） | 36.0（33.5〜95.7） |
| SQLite 3.54.1 | 100 × 1,000 | 68.0（62.9〜120） | 10.7（10.0〜20.2） | 6.3（5.8〜10.3） |
| PostgreSQL 14.25 | 100 × 10 | 6.7（5.4〜21.2） | 17.5（12.7〜37.9） | 12.1（9.6〜35.8） |
| PostgreSQL 14.25 | 500 × 10 | 23.4（19.8〜34.3） | 76.6（61.9〜122） | 42.7（36.6〜58.8） |
| PostgreSQL 14.25 | 100 × 1,000 | 70.6（48.3〜112） | 11.8（10.1〜36.5） | 7.6（6.0〜14.5） |

単位は ms で、中央値（最小〜最大）。1 ページ 10 件を `Loader.call` で解決する時間を、変更前と変更後のプロセスを交互に 3 回ずつ、各 20 回測った。ロードアベレージは 12〜30（12 コア）。MySQL では測っていない。組み立ては同じ Ruby のコードなので、同じくらい減ると見込む（推測）。以下の表の `:union` は変更前の値である。

## v0.2 の戦略（2026-12-23）

Gem に入れた `:window`、`:lateral`、`:union` を、親ごとの SQL と比べた。親 100 件の `comments(first: 10)` を `Loader.call` で解決する時間で、Ruby の処理を含む。スクリプトは benchmark/strategies.rb。

- PostgreSQL の `:auto` は `:lateral`、MySQL の `:auto` は `:union` にした。
- MySQL 8.4 の LATERAL は速くならなかった。索引が並び順の列まで含んでいても、LATERAL の中では親の子をすべて読んで並べ替える（EXPLAIN ANALYZE に `Sort ... limit input to 11 row(s) per chunk` と `rows=1000 loops=100` が出る）。親のキーが定数なら索引の順に 11 行だけ読むので、親ごとの `LIMIT` を `UNION ALL` でつなぐ形にした。
- `:union` は親ごとに SQL の断片を組み立てて計画させるため、子が少ないと window より遅い（親 1 件あたり約 0.2 ms）。window の遅さは子の数に比例して際限なく増えるので、`:auto` では `:union` を選ぶ。

| DB | 子/親 | per-parent | window | union | lateral |
|---|---:|---:|---:|---:|---:|
| PostgreSQL 14.25 | 10 | 172（73〜465） | 10.9（7.0〜144） | 41.0（20.5〜311） | 12.0（7.8〜253） |
| PostgreSQL 14.25 | 1,000 | 330（45〜1239） | 505（271〜1458） | 38.4（10.9〜213） | 17.4（5.9〜288） |
| MySQL 8.4.13 | 10 | 430（186〜896） | 11.6（6.0〜59.5） | 34.9（12.2〜166） | — |
| MySQL 8.4.13 | 1,000 | 313（171〜662） | 119（59〜279） | 32.3（18.3〜149） | — |
| MySQL 8.4.13 | 10,000 | 587（390〜1583） | 4022（3231〜5307） | 173（53〜497） | — |

単位は ms で、中央値（最小〜最大）。30 回（MySQL の 10,000 件は 7 回）を交互に実行し、結果は毎回 per-parent と照合して食い違い 0 件だった。索引は `(post_id, created_at DESC, id DESC)`。索引が `post_id` だけのときは、PostgreSQL の子 1,000 件で window 480 ms、lateral 445 ms と差がなかった。測定中のロードアベレージは 57〜67（12 コア）と高く、幅が大きい。比較に使えるのは、同じ実行の中の差である。

### 深いページ

キーセットの条件に、先頭の列だけの範囲（`created_at <= ?`）を足した。`created_at < ? OR (created_at = ? AND id < ?)` だけでは、PostgreSQL の索引走査がカーソルより前の行をすべて読んで捨てていた（子 10,000 件の 90% の位置で `Rows Removed by Filter: 9001`）。

| 戦略 | カーソルの位置 | 足す前 | 足したあと |
|---|---:|---:|---:|
| PostgreSQL lateral | 50% | 7.38（4.39〜22.6） | 1.88（1.28〜59.8） |
| PostgreSQL lateral | 90% | 28.5（7.98〜207） | 7.41（0.83〜34.6） |
| MySQL union | 50% | 2.68（2.22〜27.0） | 3.49（1.63〜24.3） |
| MySQL union | 90% | 3.95（1.50〜19.4） | 3.46（1.68〜25.3） |

親 1 件、子 10,000 件、20 回を交互に実行した。MySQL は OR のままでも範囲として読めるので、差はばらつきの範囲に収まる。

## v0.1 の時点の比較（2026-12-20）

設計書 §16「PostgreSQL での既定の戦略」を決めるために、作業手順書の手順 5 に沿って測った。`comments(first: 10)` を親 100 件ぶん解決する時間を、次の 3 通りで比べた。

- per-parent：親ごとに `post.comments.order(created_at: :desc, id: :desc).limit(11)` を発行する（SQL 100 本）
- window：本 Gem の `Loader.call`（ウィンドウ関数の SQL 1 本。totalCount は選択しない）
- lateral：試作の、`unnest(ARRAY[...]) WITH ORDINALITY` と `CROSS JOIN LATERAL (... LIMIT 11)` の生 SQL 1 本を `select_all` して `instantiate` する（v0.2 の候補。Gem には入っていない）

### 結論

PostgreSQL での既定は LATERAL にする（v0.2 で実装）。親 1 件あたりの子が 1,000 件では、window は per-parent とほぼ同じ時間（中央値 121 ms と 118 ms）で、lateral は 7 ms だった。子が 10 万件では、window は中央値 42 秒、lateral は 25 ms だった。子が 10 件では、window と lateral の差は測定のばらつきより小さかった（中央値 8.9 ms と 7.7 ms、範囲はどちらも 5〜29 ms）。

window が遅い理由は実行計画で確かめた。子 10 万件のとき、window は 100 件の親に属する 1,000 万行すべてを索引から読み（`rows=10000000`、`Buffers: read=122850`）、全行に順位を付けてから、9,998,900 行を捨てている。lateral は親ごとに索引の先頭から 11 行だけ読む（`loops=100`、`rows=11`、計 511 バッファ）。読む行数は SQL の形で決まるため、メモリの設定を大きくしても、window が読む行数は変わらない（推測。設定を変えた測定はしていない）。

v0.1 は window だけなので、親 1 件あたりの子が数千件を超える関連では、親ごとの SQL より遅くなりうる。README の「Limitations in 0.1」に書いた。

### 環境と方法

| 項目 | 値 |
|---|---|
| マシン | Apple M4 Pro（12 コア：高性能 8、高効率 4）、メモリ 48 GB、macOS 26.3 |
| PostgreSQL | 14.25（Homebrew）。設定は既定のまま：shared_buffers=128MB、work_mem=4MB、random_page_cost=4、effective_cache_size=4GB、max_parallel_workers_per_gather=2 |
| Ruby とライブラリ | Ruby 4.0.10、activerecord 8.1.4.1、graphql 2.6.16、pg 1.7.1 |
| データ | 親 100 件。子は親ごとに 10 件、1,000 件、10 万件の 3 通り（最大 1,000 万行）。`generate_series` で投入し、`created_at` は 1 秒ずつずらした。索引は `(post_id, created_at DESC, id DESC)`。投入後に `VACUUM ANALYZE` |
| 回数 | 各データで、3 通りを 1 回ずつ交互に実行する組を、ウォームアップ 3 組のあと 30 組。中央値、最小、最大を載せる |
| 正しさ | 毎回、3 通りが返した子の ID 列を per-parent の結果と比べた。食い違いはすべて 0 件 |

測定中のマシンは別の処理（コンパイルなど）で混んでいた。ロードアベレージは開始時 31.9、終了時 22.3（12 コア）だった。止められなかったので、3 通りを交互に実行して、どれも同じ混み具合で測られるようにした。最小と最大の幅が大きいのはこのためである。手順書の PostgreSQL 16 ではなく、手元の 14 で測った。15 以降の WindowAgg に付く Run Condition は 14 にはない。設計書 §7.3 のとおり、16 でも window は親に属する行をすべて読む（設計書の記述による。16 では測っていない）。

この節の数値は、その後書き直す前の benchmark/strategies.rb で測った。今のスクリプトを実行するには、次のコマンドを使う。

```sh
createdb nested_connections_bench
bundle exec ruby benchmark/strategies.rb            # 10 1000 100000
ROUNDS=5 bundle exec ruby benchmark/strategies.rb 10 1000
```

### 結果
### 10 children per parent (1000 comments, loaded in 0.1 s)
| strategy | median ms | min ms | max ms | wrong results |
|---|---:|---:|---:|---:|
| per-parent | 79.23 | 39.81 | 257.31 | 0 |
| window | 8.88 | 4.65 | 23.32 | 0 |
| lateral | 7.65 | 4.56 | 28.89 | 0 |

<details><summary>EXPLAIN (ANALYZE, BUFFERS): per-parent (one of 100)</summary>

```
Limit  (cost=13.00..13.02 rows=10 width=27) (actual time=0.080..0.081 rows=10 loops=1)
  Buffers: shared hit=12
  ->  Sort  (cost=13.00..13.02 rows=10 width=27) (actual time=0.079..0.080 rows=10 loops=1)
        Sort Key: created_at DESC, id DESC
        Sort Method: quicksort  Memory: 25kB
        Buffers: shared hit=12
        ->  Bitmap Heap Scan on comments  (cost=4.35..12.83 rows=10 width=27) (actual time=0.018..0.074 rows=10 loops=1)
              Recheck Cond: (post_id = 1)
              Heap Blocks: exact=7
              Buffers: shared hit=12
              ->  Bitmap Index Scan on index_comments_on_post_id_and_created_at_and_id  (cost=0.00..4.35 rows=10 width=0) (actual time=0.015..0.015 rows=10 loops=1)
                    Index Cond: (post_id = 1)
                    Buffers: shared hit=5
Planning:
  Buffers: shared hit=5
Planning Time: 0.076 ms
Execution Time: 0.094 ms
```

</details>

<details><summary>EXPLAIN (ANALYZE, BUFFERS): window</summary>

```
Incremental Sort  (cost=73.50..120.49 rows=333 width=35) (actual time=1.486..2.376 rows=1000 loops=1)
  Sort Key: comments.post_id, comments.__nc_rn
  Presorted Key: comments.post_id
  Full-sort Groups: 25  Sort Method: quicksort  Average Memory: 28kB  Peak Memory: 28kB
  Buffers: shared hit=8
  ->  Subquery Scan on comments  (cost=73.08..108.08 rows=333 width=35) (actual time=1.457..1.958 rows=1000 loops=1)
        Filter: (comments.__nc_rn <= 11)
        Buffers: shared hit=8
        ->  WindowAgg  (cost=73.08..95.58 rows=1000 width=35) (actual time=1.456..1.886 rows=1000 loops=1)
              Buffers: shared hit=8
              ->  Sort  (cost=73.08..75.58 rows=1000 width=27) (actual time=1.448..1.487 rows=1000 loops=1)
                    Sort Key: comments_1.post_id, comments_1.created_at DESC, comments_1.id DESC
                    Sort Method: quicksort  Memory: 103kB
                    Buffers: shared hit=8
                    ->  Seq Scan on comments comments_1  (cost=0.25..23.25 rows=1000 width=27) (actual time=0.011..0.229 rows=1000 loops=1)
                          Filter: (post_id = ANY ('{1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79,80,81,82,83,84,85,86,87,88,89,90,91,92,93,94,95,96,97,98,99,100}'::bigint[]))
                          Buffers: shared hit=8
Planning Time: 0.540 ms
Execution Time: 2.427 ms
```

</details>

<details><summary>EXPLAIN (ANALYZE, BUFFERS): lateral</summary>

```
Nested Loop  (cost=13.00..1323.49 rows=1000 width=35) (actual time=0.034..2.482 rows=1000 loops=1)
  Buffers: shared hit=952
  ->  Function Scan on unnest parent  (cost=0.00..1.00 rows=100 width=16) (actual time=0.008..0.018 rows=100 loops=1)
  ->  Limit  (cost=13.00..13.02 rows=10 width=27) (actual time=0.020..0.021 rows=10 loops=100)
        Buffers: shared hit=952
        ->  Sort  (cost=13.00..13.02 rows=10 width=27) (actual time=0.020..0.020 rows=10 loops=100)
              Sort Key: comments.created_at DESC, comments.id DESC
              Sort Method: quicksort  Memory: 25kB
              Buffers: shared hit=952
              ->  Bitmap Heap Scan on comments  (cost=4.35..12.83 rows=10 width=27) (actual time=0.005..0.010 rows=10 loops=100)
                    Recheck Cond: (post_id = parent.id)
                    Heap Blocks: exact=748
                    Buffers: shared hit=952
                    ->  Bitmap Index Scan on index_comments_on_post_id_and_created_at_and_id  (cost=0.00..4.35 rows=10 width=0) (actual time=0.002..0.002 rows=10 loops=100)
                          Index Cond: (post_id = parent.id)
                          Buffers: shared hit=204
Planning Time: 0.245 ms
Execution Time: 2.571 ms
```

</details>

### 1000 children per parent (100000 comments, loaded in 1.5 s)
| strategy | median ms | min ms | max ms | wrong results |
|---|---:|---:|---:|---:|
| per-parent | 118.23 | 28.87 | 292.35 | 0 |
| window | 120.75 | 38.33 | 296.47 | 0 |
| lateral | 6.96 | 3.21 | 48.45 | 0 |

<details><summary>EXPLAIN (ANALYZE, BUFFERS): per-parent (one of 100)</summary>

```
Limit  (cost=0.42..12.64 rows=11 width=28) (actual time=0.008..0.010 rows=11 loops=1)
  Buffers: shared hit=4
  ->  Index Scan using index_comments_on_post_id_and_created_at_and_id on comments  (cost=0.42..1052.37 rows=947 width=28) (actual time=0.008..0.009 rows=11 loops=1)
        Index Cond: (post_id = 1)
        Buffers: shared hit=4
Planning Time: 0.044 ms
Execution Time: 0.016 ms
```

</details>

<details><summary>EXPLAIN (ANALYZE, BUFFERS): window</summary>

```
Sort  (cost=10581.52..10664.86 rows=33333 width=36) (actual time=121.356..121.374 rows=1100 loops=1)
  Sort Key: comments.post_id, comments.__nc_rn
  Sort Method: quicksort  Memory: 134kB
  Buffers: shared hit=1622
  ->  Subquery Scan on comments  (cost=0.42..8077.44 rows=33333 width=36) (actual time=0.020..120.819 rows=1100 loops=1)
        Filter: (comments.__nc_rn <= 11)
        Rows Removed by Filter: 98900
        Buffers: shared hit=1622
        ->  WindowAgg  (cost=0.42..6827.44 rows=100000 width=36) (actual time=0.019..109.669 rows=100000 loops=1)
              Buffers: shared hit=1622
              ->  Index Scan using index_comments_on_post_id_and_created_at_and_id on comments comments_1  (cost=0.42..4827.44 rows=100000 width=28) (actual time=0.014..35.060 rows=100000 loops=1)
                    Index Cond: (post_id = ANY ('{1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79,80,81,82,83,84,85,86,87,88,89,90,91,92,93,94,95,96,97,98,99,100}'::bigint[]))
                    Buffers: shared hit=1622
Planning Time: 0.454 ms
Execution Time: 121.416 ms
```

</details>

<details><summary>EXPLAIN (ANALYZE, BUFFERS): lateral</summary>

```
Nested Loop  (cost=0.42..1260.11 rows=1100 width=36) (actual time=0.012..0.357 rows=1100 loops=1)
  Buffers: shared hit=410
  ->  Function Scan on unnest parent  (cost=0.00..1.00 rows=100 width=16) (actual time=0.004..0.007 rows=100 loops=1)
  ->  Limit  (cost=0.42..12.37 rows=11 width=28) (actual time=0.002..0.003 rows=11 loops=100)
        Buffers: shared hit=410
        ->  Index Scan using index_comments_on_post_id_and_created_at_and_id on comments  (cost=0.42..1087.11 rows=1000 width=28) (actual time=0.002..0.003 rows=11 loops=100)
              Index Cond: (post_id = parent.id)
              Buffers: shared hit=410
Planning Time: 0.152 ms
Execution Time: 0.390 ms
```

</details>

### 100000 children per parent (10000000 comments, loaded in 226.6 s)
| strategy | median ms | min ms | max ms | wrong results |
|---|---:|---:|---:|---:|
| per-parent | 306.37 | 31.19 | 1401.38 | 0 |
| window | 42255.14 | 20317.56 | 54147.37 | 0 |
| lateral | 24.99 | 5.05 | 219.10 | 0 |

<details><summary>EXPLAIN (ANALYZE, BUFFERS): per-parent (one of 100)</summary>

```
Limit  (cost=0.56..12.49 rows=11 width=30) (actual time=0.019..0.021 rows=11 loops=1)
  Buffers: shared hit=5
  ->  Index Scan using index_comments_on_post_id_and_created_at_and_id on comments  (cost=0.56..108095.23 rows=99667 width=30) (actual time=0.018..0.019 rows=11 loops=1)
        Index Cond: (post_id = 1)
        Buffers: shared hit=5
Planning Time: 1.317 ms
Execution Time: 0.062 ms
```

</details>

<details><summary>EXPLAIN (ANALYZE, BUFFERS): window</summary>

```
Incremental Sort  (cost=8043.53..833356.74 rows=2113274 width=38) (actual time=1810.358..33051.118 rows=1100 loops=1)
  Sort Key: comments.post_id, comments.__nc_rn
  Presorted Key: comments.post_id
  Full-sort Groups: 34  Sort Method: quicksort  Average Memory: 27kB  Peak Memory: 27kB
  Buffers: shared hit=435 read=122850
  ->  Subquery Scan on comments  (cost=0.56..567312.23 rows=2113274 width=38) (actual time=0.021..33049.667 rows=1100 loops=1)
        Filter: (comments.__nc_rn <= 11)
        Rows Removed by Filter: 9998900
        Buffers: shared hit=435 read=122850
        ->  WindowAgg  (cost=0.56..488064.44 rows=6339823 width=38) (actual time=0.020..30297.037 rows=10000000 loops=1)
              Buffers: shared hit=435 read=122850
              ->  Index Scan using index_comments_on_post_id_and_created_at_and_id on comments comments_1  (cost=0.56..361267.98 rows=6339823 width=30) (actual time=0.014..12578.389 rows=10000000 loops=1)
                    Index Cond: (post_id = ANY ('{1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,36,37,38,39,40,41,42,43,44,45,46,47,48,49,50,51,52,53,54,55,56,57,58,59,60,61,62,63,64,65,66,67,68,69,70,71,72,73,74,75,76,77,78,79,80,81,82,83,84,85,86,87,88,89,90,91,92,93,94,95,96,97,98,99,100}'::bigint[]))
                    Buffers: shared hit=435 read=122850
Planning Time: 1.234 ms
Execution Time: 33051.285 ms
```

</details>

<details><summary>EXPLAIN (ANALYZE, BUFFERS): lateral</summary>

```
Nested Loop  (cost=0.56..1270.49 rows=1100 width=38) (actual time=0.034..2.736 rows=1100 loops=1)
  Buffers: shared hit=254 read=257
  ->  Function Scan on unnest parent  (cost=0.00..1.00 rows=100 width=16) (actual time=0.004..0.020 rows=100 loops=1)
  ->  Limit  (cost=0.56..12.47 rows=11 width=30) (actual time=0.018..0.025 rows=11 loops=100)
        Buffers: shared hit=254 read=257
        ->  Index Scan using index_comments_on_post_id_and_created_at_and_id on comments  (cost=0.56..108319.01 rows=100001 width=30) (actual time=0.017..0.022 rows=11 loops=100)
              Index Cond: (post_id = parent.id)
              Buffers: shared hit=254 read=257
Planning Time: 0.377 ms
Execution Time: 2.922 ms
```

</details>
