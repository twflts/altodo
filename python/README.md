# altodo.py — altodo Python CLI

`altodo.py` は、`.altodo` ファイルをコマンドラインから絞り込み・アーカイブ移動するための単一ファイル Python CLI ツールである。
Python 3.10 以上と標準ライブラリのみで動作し、外部パッケージのインストールは不要である（MIT ライセンス）。

- AI エージェント向けの簡潔な英語リファレンス: `altodo_py_README_compact.md`
- フォーマット仕様: `../doc/altodo_spec_compact.md`（詳細版: `../doc/altodo_spec.md`）
- 詳細仕様・異常系設計: `doc/spec.md`


## 機能概要

本ツールは単一スクリプトに 3 つのサブコマンドを備える（`--version` でバージョン表示、オプションの曖昧略称は無効）。

- `filter`: `altodo.el` 互換 DSL・拡張 DSL（優先度段階・`done-date`・`recent:N`・括弧付き論理式）および簡易 CLI オプションで複数ファイルまたは標準入力から条件一致行・タグ値を抽出し、標準出力へ出力する
- `move-done`: 完了（`[x]`）・廃止（`[~]`）タスクを done ファイルへ一括移動する。親見出し階層パスの保持、Setext 見出しの ATX 正規化、`#done` 経過日数判定、同時編集検知、原子的ファイル置換に対応する
- `lint`: 未閉じフェンス、`#done` 欠落、未完了への `#done` 付与、重複 `#id`、孤立 `#dep`、インデント・タスク記法誤りを検出する


## セットアップと実行

`altodo.py` 単体を任意のディレクトリへコピーするだけで利用できる。

```bash
# 直接実行する場合
chmod +x altodo.py
./altodo.py --help

# python3 経由で実行する場合
python3 altodo.py filter --help
python3 altodo.py move-done --help
```

AI エージェントと併用して配布する場合は、`altodo.py`・`altodo_py_README_compact.md`・`altodo_spec_compact.md` の 3 ファイルを同じ場所へ配置する。


## `filter` サブコマンド

```text
python3 altodo.py filter [FILE...] [OPTIONS]
```

`FILE` を省略するか `-` を指定すると標準入力から読み込む。複数ファイルを指定すると各ファイルを順に処理し、行出力時は `PATH:` を前置する。
意図しない全量出力を防ぐため、フィルタ条件を 1 つも指定しない実行は終了コード `2` で失敗する（全行出力は `-p any-line`、`--print-tag TAG` 指定時は `tag:TAG` を自動適用する）。


### 基本的な使い方

```bash
# 未着手 ([ ]) と進行中 ([@]) のみ抽出（既定の --context heading-only で親見出し付き出力）
python3 altodo.py filter todo.altodo -s "[ ],[@]"

# マッチ行のみを元ファイルの行番号付きで出力
python3 altodo.py filter todo.altodo -s open,progress -c none -n

# 括弧付き論理式で優先度 2 以上かつ今週期日の未完了タスクを抽出
python3 altodo.py filter todo.altodo -p "(open or progress) and priority:>=2 and due-date:this-week"

# タグ・担当者・期日を簡易オプションで AND 結合
python3 altodo.py filter todo.altodo --tag work --person alice --due within:7

# 複数条件を OR 結合し、該当タスク件数のみ取得
python3 altodo.py filter todo.altodo --tag urgent --priority --combine or --count

# パイプ経由で標準入力を絞り込み、付随する複数行コメントも表示
cat todo.altodo | python3 altodo.py filter - -p "tag:design" -c all
```


### 絞り込み条件オプション

以下のオプションは複数回指定できる。複数指定時は既定で AND 結合となり、`--combine or` で OR 結合、`--invert` で結合後の結果を反転できる。

- `-p, --pattern DSL`: レガシー DSL または括弧付き論理式構文のパターン文字列
- `-s, --state STATES`: タスク状態の絞り込み。カンマ区切りで複数指定でき、状態名（`open`・`progress`・`waiting`・`done`・`cancelled`）、ブラケット表記（`[ ]`・`[@]`・`[w]`・`[x]`・`[~]`）、1 文字表記（` `・`@`・`w`・`x`・`~`）を受け付ける。1 つの `-s` 内の複数値は OR として評価する
- `--due COND` / `--start COND` / `--done-date COND`: 期日・開始日・`#done` 完了日の条件（各 `*-date:COND` と同値）
- `--tag TAG` / `--person NAME`: タグ・担当者による絞り込み（先頭の `#`・`@` は省略可）
- `--priority` / `--priority-level SPEC` / `--star`: 優先度フラグ・優先度段階（`1`〜`3`、`>=2` など）・スターフラグ
- `--heading REGEXP`: 見出し配下のタスク行・`///` 行・複数行コメント行の絞り込み（Python `re` 正規表現）
- `--text STRING` / `--regexp REGEXP`: タスク行・`///` 行に対する部分文字列一致・正規表現一致
- `--level N`: ネストレベル（先頭スペース数を 4 で割った商）が N の行
- `--combine {and,or}`（既定 `and`） / `--invert`（既定オフ）: 複数条件の結合方法と結果反転


### 出力制御・日付オプション

#### 出力・集計オプション

- `-c, --context {heading-only,parents,all,none}`（既定 `heading-only`）:
  - `heading-only`: マッチ行に加え、包含する親見出し（ATX・Setext 題と下線）と区切り空行（連続空行は 1 行へ圧縮）を出力する
  - `parents`: `heading-only` に加え、マッチ行の全祖先タスク行をルートまで出力する
  - `all`: `heading-only` に加え、マッチ行に付随する複数行コメントも出力する
  - `none`: マッチした行のみ出力する
- `--multiline-comment {auto,show,hide}`（既定 `auto`）: 複数行コメントの出力制御（`auto` は `--context all` 時のみ出力、`show` は常に出力、`hide` は常に出力しない）
- `-n, --line-number`: 各出力行の先頭に、元ファイルの 1 始まり行番号を `N:` 形式で付与する
- `--print-tag TAG`: マッチ行から指定タグの値（例: `id`）を 1 行 1 値で抽出出力する（複数ファイルから一括抽出可能）
- `-q, --quiet`: 出力を抑制し、マッチあり=終了コード `0`、0 件=終了コード `1` を返す（複数ファイル指定時は全入力ファイルの実在・読み取り可否を事前検証する）
- `--count` / `--count-include-others`: マッチ件数のみ 1 行で出力する。既定ではタスク行のみ計上し、`--count-include-others` 指定時はコメント行・見出し行なども計上する
- `--count-by {state,person,tag:NAME}`: 状態別・担当者別・タグ値別の件数を `KEY<TAB>COUNT` 形式で集計出力する（条件省略可、`--count`・`-q`・`--print-tag` と併用不可）


#### 照合・日付オプション

- `--case-sensitive`: `text`・`regexp`・`heading`・`parent-task-regexp`・`root-task-regexp`・`multiline-comment-contains` で大文字小文字を区別する（既定は区別しない）
- `--date-format FORMAT`（既定 `%Y-%m-%d`）: 入力および条件内の日付書式（`%Y`・`%m`・`%d` を各 1 回含み、未対応 `%` 指定子を含まないこと）
- `--week-start {0..6}`（既定 `0`）: `this-week` 判定に用いる週開始曜日（`0` は日曜、`1` は月曜、…、`6` は土曜）
- `--today YYYY-MM-DD`（既定はローカル現在日）: 相対日付条件の基準日を固定する


## DSL リファレンス

演算子名・パターン名は小文字のみを受け付ける。未知のパターン名や不正な正規表現・存在しない日付はコンパイル時に終了コード `2` で失敗する。
正規表現エンジンには Python 標準の `re` を使用する。

インラインコード（バッククォート囲み）内、フェンス付きコードブロック内、および Markdown 見出し内の `#tag`・`@person`・日付はフィルタ照合の対象外である。


### 単純パターン（14 種）

- 状態（5 種）: `open`、`progress`、`waiting`、`done`、`cancelled`
- フラグ（2 種）: `priority`（優先度 1〜3 いずれかを持つタスク行・`///` 行）、`star`（スターを持つタスク行・`///` 行）
- 行種別・構造（7 種）: `has-multiline-comment`、`task`、`comment`、`multiline-comment`、`heading`、`empty-line`、`any-line`


### 引数付きパターン（19 種）

#### 単一条件（8 種）

- `tag:NAME` / `tag:NAME:VALUE`（タグ名は大小区別なし、値は大小区別あり。値に空白を含むタグ `#owner:"john doe"` は `tag:"owner:john doe"` または `tag-value:"owner john doe"` で検索する）
- `person:NAME`（担当者名、大小区別なし）
- `priority:SPEC`（`1`〜`3` または `>`・`<`・`=`・`>=`・`<=` + `1`〜`3`。優先度なしの行は不一致）
- `text:STRING` / `regexp:REGEXP`（タスク行・`///` 行が対象）
- `level:N`（0 以上の整数）
- `heading:REGEXP`（一致見出し配下のタスク行・`///` 行・複数行コメント行。子見出し配下を含む）
- `tag-value:KEY SPEC`（完全一致 `KEY VALUE`、OR 一致 `KEY (V1 V2)`、数値比較 `KEY (OP N)`）


#### 複数値・階層・コメント（8 種）

- `state-any:S1,S2,...`（`S` は状態名 `open`・`progress`・`waiting`・`done`・`cancelled` のみ。`-s` のような `[ ]` 表記は不可）、`has-any-flag:star,priority`、`has-any-tag:T1,T2,...`、`has-all-tags:T1,T2,...`、`has-any-person:P1,P2,...`（レガシー論理演算内では `,` の代わりに `|` 区切りを使う）
- `parent-task-regexp:REGEXP`（自身または直接の親タスク行が一致。見出しでリセット）
- `root-task-regexp:REGEXP`（自身またはインデント 0 のルート親タスク行が一致。見出しでリセット）
- `multiline-comment-contains:REGEXP`（付随する複数行コメントのいずれかの行が一致）


#### 日付条件（3 種、タスク行・`///` 行のみ対象）

- `due-date:COND`（`-> DATE`）、`start-date:COND`（`DATE ->`）、`done-date:COND`（`#done` の解決済みローカル暦日）

| 条件                                  | 対象種別                         | 意味                                           |
|---------------------------------------|----------------------------------|------------------------------------------------|
| `today` / `tomorrow`                  | 共通                             | 基準日当日 / 翌日                              |
| `this-week` / `this-month`            | 共通                             | 基準日から週末 / 月末まで                      |
| `within:N` / `recent:N` / `past:N`    | 共通                             | 未来 N 日以内 / 直近過去 N 日以内 / N 日以上前 |
| `DATE` / `before:DATE` / `after:DATE` | 共通                             | 指定日一致 / より前 / より後                   |
| `between:START:END`                   | 共通                             | `START <= date <= END`（逆転エラー）           |
| `overdue`                             | `due-date`                       | 基準日より前（期日超過）                       |
| `passed` / `not-yet`                  | `start`（`passed` は `done` 可） | 基準日より前 / より後                          |


### 論理演算（括弧付き論理式とレガシー記法）

新規記述では、ネストや空白・カンマ付き引数に強い括弧付き論理式構文を推奨する。

- 優先順位: `not` > `and` > `or`（入れ子上限 64）
- クォート引数: 全引数付きパターンで、空白・カンマ・括弧を含む引数をダブルクォートで囲める（単独指定 `person:"u1"`・`tag:"owner:john doe"` でも引用符が解除される）。内部のエスケープは `\"` と `\\` のみ有効なため、引用符内の正規表現で `\[` を書く場合は `regexp:"^\\[ \\]"` のようにバックスラッシュを二重化する（引用符なしの `regexp:^\[ \]` も可）
- 例: `(open or progress) and not tag:hold`、`text:"a, b" and priority:>=2`
- レガシー記法（後方互換）: `and:P1,P2,...`、`or:P1,P2,...`、`not:P`（`not:` への複数オペランド指定はエラー）


## `move-done` サブコマンド

```text
python3 altodo.py move-done FILE [OPTIONS]
```

完了（`[x]`）および廃止（`[~]`）タスクを done ファイルへ一括移動する。標準入力 `-` は指定できない。
ファイルを書き換える操作のため、初回や条件確認時は `--dry-run -v` の併用を推奨する。


### 基本的な使い方

```bash
# 移動対象と移動先を事前確認（ファイルは変更しない）
python3 altodo.py move-done todo.altodo --dry-run -v

# 既定の todo_done.altodo へ移動（通常成功時は無出力）
python3 altodo.py move-done todo.altodo

# 移動先を指定し、完了から 7 日以上経過したタスクのみ移動して件数を表示
python3 altodo.py move-done todo.altodo -o archive/done.altodo --after-days 7 -v

# 親タスクの状態にかかわらず、終了済みの単一行 (+ 複数行コメント) 単位で移動
python3 altodo.py move-done todo.altodo --unit line
```


### オプション一覧

| オプション                         | 既定値             | 説明                                                              |
|------------------------------------|--------------------|-------------------------------------------------------------------|
| `-o, --done-file PATH`             | `<stem>_done<ext>` | 移動先パス（例: `notes/todo.altodo` → `todo_done.altodo`）       |
| `--done-suffix STR`                | `_done`            | `-o` 省略時に語幹へ付ける接尾辞（空・`/`・`\`・`..` 不可）        |
| `--unit {subtree,line}`            | `subtree`          | `subtree`: 全終了サブツリー / `line`: 単一行と複数行コメント      |
| `--after-days N`                   | なし               | `#done` の解決済みローカル暦日が基準日から N 日以上前のみ移動     |
| `--include-cancelled-without-done` | オフ               | `--after-days` 時も `#done` なしの廃止タスク（`[~]`）を移動       |
| `--date-format FMT`                | `%Y-%m-%d`         | `#done` フォールバック解析用の日付書式                            |
| `--today YYYY-MM-DD`               | ローカル現在日     | `--after-days` の経過日数計算に用いる基準日                       |
| `--allow-done-file`                | オフ               | 既に `--done-suffix` で終わる入力ファイルへの実行を許可           |
| `--dedup`                          | オフ               | done 末尾に同一ブロック既存時は重複追記を省略（失敗後再実行用）   |
| `--dry-run`                        | オフ               | 書き込みせず対象件数・パス（`-v` 時は内容・スキップ理由）を表示   |
| `-v, --verbose`                    | オフ               | 移動件数（`subtree` はルート数、`line` は行数）とスキップ理由表示 |
| `--json`                           | オフ               | 移動結果またはエラー情報を JSON 形式で標準出力へ出力              |


### 見出し階層の保持と安全なファイル更新

- 見出し階層パス保持: 移動元タスクを包含する全親見出し（Setext は ATX へ正規化、コードブロック内 `#` と YAML front matter は除外）を done ファイル上で最長一致照合し、既存セクション配下または不足見出し（既存が見出し直後空行スタイルなら空行も自動追従）を補って挿入する。done ファイルに同一パスの見出しが複数存在する場合は、先頭に出現した見出しのセクション末尾へ追記する。見出しなしのタスクは done ファイル先頭（最初の見出し直前）の見出しなし領域へ配置する
- 未閉じコメントフェンス保護: 複数行コメント内のコードフェンスに対応する閉じフェンスがない場合、通常コメント行として扱い後続の見出し・未完了タスクを巻き込まない
- `#done` タイムゾーン解釈: オフセット付き ISO 8601（`Z`・`±HH:MM`・`±HHMM`・`±HH`、任意桁小数秒）および 9 桁以上の Unix 秒はローカルタイムゾーンの暦日へ変換してから `--after-days` を判定する
- 原子的更新と同時編集保護: 元ファイル・done ファイル双方の親ディレクトリ権限を事前検証し、読み込み時のファイル指紋（mtime・サイズ・inode）を書き込み直前に再確認して外部編集を検知する。`done ファイル → 元ファイル` の順に一時ファイル + `fsync` + `os.replace` で実体ファイルを置換し、既存パーミッション（新規 done は `0o666 & ~umask`）・改行コード（新規 done は元ファイルから引き継ぎ）・UTF-8 BOM を保持する。なお、`os.replace` による置換はシンボリックリンク先を維持するが、ハードリンクは別 inode へ切り離される
- 途中失敗後の再実行（`--dedup`）: 通常実行では同文・同日の別タスクを誤って捨てないよう重複スキップを行わない。done ファイル更新成功後に元ファイル更新が失敗した場合は、`--dedup` を付けて再実行すると対象セクション末尾に同一ブロックが既存のエントリの重複追記をスキップし、元ファイルからの削除のみを行う（`-v` / `--dry-run` 時にスキップ件数を表示）
- 0 件時の無変更: 移動対象が 0 件の場合、元ファイル・done ファイルのいずれも作成・更新しない（`-v` 指定時は `Moved 0 task(s) (no files modified)` を表示）


## `lint` サブコマンド

```text
python3 altodo.py lint [FILE...] [--ref FILE]... [--ignore CODE]... [--date-format FMT]
                       [--max-depth N] [--max-line-length N] [--max-roots-per-heading N]
                       [--require-id {roots,all}] [--id-pattern REGEX]
```

複数ファイルを指定した場合、すべての入力ファイルを 1 つの共有 ID 名前空間として検査する（別ファイル間の `#dep` 解決およびファイル間の `duplicate-id`・反復版 Tarjan SCC による `O(V + E)` `circular-dep` 検出に対応）。`--ref FILE`（複数指定可）は `#id` / `#dep` の参照解決のみに用い、参照ファイル自身の警告は出力しない。`--ignore CODE`（複数指定・カンマ区切り可）で指定した検査コードを除外でき、問題 0 件は終了コード `0`、1 件以上は `1`、未知コードや不正オプション指定は `2` を返す。

検出する検査コード（既定 14 種 ＋ 任意規約 5 種 = 全 19 種）:

- `unclosed-code-fence` / `unclosed-comment-fence`: 未閉じのトップレベルまたは複数行コメント内コードフェンス
- `done-missing-timestamp` / `cancelled-missing-timestamp` / `open-with-done-tag` / `duplicate-done-tag`: 完了（`[x]`）・廃止（`[~]`）それぞれの `#done` 不備、未完了タスクの `#done`、同一行の `#done` 重複
- `empty-id` / `duplicate-id` / `dangling-dep` / `circular-dep`: 空 `#id:`、`#id` 重複、未定義 `#dep`、循環 `#dep`
- `empty-seq-tasks` / `invalid-date`: 子タスクのない `#seq-tasks`、開始日・期日・`#group-start`・`#group-due` の存在しない日付
- `invalid-indent` / `invalid-task-syntax`: 4 の倍数以外のインデント、タブインデント・大文字状態・状態マーク直後の空白欠落
- 任意規約（オプション指定時のみ有効）: `max-depth-exceeded`（`--max-depth`）、`line-too-long`（`--max-line-length`）、`too-many-roots-per-heading`（`--max-roots-per-heading`）、`missing-id`（`--require-id`）、`invalid-id-format`（`--id-pattern`）


## 終了コードとトラブルシューティング

| 終了コード | 分類             | 主な原因と対処                                                                            |
|------------|------------------|-------------------------------------------------------------------------------------------|
| `0`        | 正常終了         | 抽出完了（0 件含む）、移動完了（0 件含む）、`--dry-run` 完了                              |
| `1`        | 実行時エラー     | 未存在・権限・UTF-8 不正・NUL・同一ファイル・`_done` ガード（`--allow-done-file`）        |
| `2`        | 引数・構文エラー | 条件未指定（`-p any-line`）・不正 DSL・`not:a,b`・`between` 逆転・無効日付・`move-done -` |
| `3`        | 途中失敗         | `move-done` で done 更新済・元ファイル更新失敗（`--dedup` を付けて再実行すると冪等復旧）  |


## 開発・テスト

リポジトリルートで単体テスト・結合テスト・ローカル CI・変異テストを実行できる。

```bash
# Python 単体・結合・E2E・回帰テスト
python3 -B -m unittest discover -s python/tests -v

# リポジトリ全体のローカル CI（Emacs + Python）
bash scripts/ci.sh
```
