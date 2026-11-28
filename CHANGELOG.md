# 変更履歴

このファイルは、[Keep a Changelog](https://keepachangelog.com/ja/1.1.0/) の形式に従う。バージョン番号は、`altodo.el` のヘッダー（現在は 0.1.0）に従う。


## 未リリース

### 互換性に影響する変更

- タスク行と 1 行コメント行の判定をフォーマット仕様どおり厳密化した。タスク行は半角スペースインデント・小文字 5 状態（`[ ]`、`[@]`、`[w]`、`[x]`、`[~]`）・直後の半角スペース 1 文字または行末を必須とし、`[]`、`[ ]foo`、`[X]`、`[x](url)`、タブインデントはタスク行として扱わない。1 行コメント行も半角スペースインデントのみとする
- タグ抽出と色付けでタグ末尾の空白または行末を必須とした（`#work,` や `#k:"a b"xyz` は一致しない）。また、フィルタ抽出（タグ・担当者・日付・`#done`）でもインラインコード（バッククォート囲み）内を除外する
- 日付フィルタ（`due-date:`、`start-date:`、`done-date:`）の対象行をタスク行と `///` コメント行のみに統一した（見出し内の日付は色付けのみ）
- DSL の `not:` への複数オペランド（例: `not:open,done`）および `between:START:END` の範囲逆転（`START > END`）をコンパイル時エラーとした
- `#done` タグの時差付き ISO 8601（`Z` や `±HH:MM`）をローカルタイムゾーンの暦日へ変換して比較するよう修正した（UTC 記録時の最大 1 日誤差を解消）
- 完了・廃止タスクの移動で、コードブロックおよび先頭 YAML front matter 内の `#` 行を見出しと誤認しないよう修正し、0〜3 スペース字下げ ATX 見出し・Setext 見出し（ATX 正規化）の階層パスを done ファイルへ保持するよう変更した。また見出しなしタスクは done ファイルの最初の見出し直前（front matter 直後）へ配置するよう変更した
- 複数行コメント内の未閉じコードフェンス（対応する閉じフェンスが文書後方にないフェンス）を通常コメント行として扱い、後続の見出し・未完了タスクを巻き込まないよう修正した
- DSL の `tag:`、`has-any-tag:`、`has-all-tags:`、`tag-value:` は、色付けと動的フィルタの一覧と同じタグの定義を使う。`#` は行頭または空白の直後、名前は英数字、`_`、`-` である。`tag:java` は、`#java-x`、`x#java`、`(#java)`、URL の `#java` に一致しなくなった
- DSL の `person:`、`has-any-person:` は、名前を次の空白までとして、全体に一致させる。`person:bob` は、`@bob,`、`@bob.`、`@bob.smith` に一致しなくなった（`@Bob` には一致する）
- 動的フィルタの担当者とタグは、大文字小文字を区別せず、最初に現れた表記の 1 つにまとめる。`:sort-by "alpha"` も大文字小文字を区別しない
- フェンス付きコードブロックの中の行は、状態・フラグのパターン（`done`、`open`、`priority`、`star`、`state-any:`、`has-any-flag:`）に一致しない。`# コメント` は、見出しとして扱わない
- 見出しは、その上のタスクと親子関係を持たない。`parent-task-regexp:`、`root-task-regexp:` は、見出しの下のインデント付きタスクを、見出しの前のタスクの子として扱わない
- `level:N` の N は、0 以上の整数でなければならない（従来は `level:abc` が `level:0` になった）
- `tag-value:` の `(OP N)` は、`>`、`<`、`=`、`>=`、`<=` と数だけである。`(!= 5)`、`(> abc)`、`(> 5 6)` は、誤りになる（従来は値のリストや、一致しない条件になった）
- 論理演算の空の引数（`and:open,,priority`、`and:open,priority,`）は、誤りである。引数の前後の空白は取り除く（従来は、空白を含む引数が誤りになった）
- 不正な正規表現は、`regexp:`、`parent-task-regexp:`、`root-task-regexp:`、`multiline-comment-contains:` でも、パターンのコンパイルでエラーにする（従来は、行ごとの評価でエラーになり、フィルタが中断した）
- 動的フィルタの `:exclude-person`、`:exclude-tag`、`:exclude-tag-value` は、名前の全体に一致する（従来は部分一致で、`("id")` が `#idea` も除いた）。大文字小文字は区別せず、先頭の `#`、`@` は付けても付けなくてもよい。リストでない値は、そのエントリを描画できない値として扱う
- 動的フィルタの `:dynamic-type "due"`、`"start"` は、期日（`-> DATE`）と開始日（`DATE ->`）を集める（従来は `#due:DATE`、`#start:DATE` のタグの値で、選んでも件数が 0 になった）。一覧の `%s` は `altodo-date-format` の書式の日付で、`:sort-by` が効く（`"alpha"` は時系列）
- `altodo-filter-show-overdue` は、完了・廃止のタスクを表示しない（従来は含めた）
- 未知の `:display-context`（`.altodo-locals.el` に `'all` と引用符を付けて書いた `(quote all)` など）は、メッセージを 1 回表示して `heading-only` として動作する（従来は黙って `none` に近い動作で、見出しが出なかった）。値は引用符を付けずに書く
- `:display-context` が `heading-only`（既定）と `none` のとき、マッチ行の複数行コメントを表示しない（従来は、既定の `:multiline-comment t` で表示した）。`all` のときだけ表示する。`:multiline-comment` を指定すると、指定が優先する（`t` はどの値でも表示、`nil` は `all` でも表示しない）。コメントを表示したい項目には、`:display-context all` または `:multiline-comment t` を指定する
- サイドバーのエントリで `:count-format` を省略したとき、`t` として扱う（従来は、通常のエントリは `nil`、動的フィルタと見出しは `t`）。`:title` に `%n` があれば、数に置き換わる。置き換えたくないときは `:count-format nil` を指定する
- `:count-face-rules` は、`%n` の数字だけに適用する。`:face-rules` がないときに行全体にも適用していた動作をやめた（設計書 13.6 節のとおり）
- サイドバーの内部変数 `altodo-sidebar--active-entries` と内部関数 `altodo-sidebar--update-active-entry` を削除した。クリックしたエントリは `altodo-sidebar--selected-filters`（`altodo-sidebar--selection-mode` が `single`）に入る
- `.altodo-locals.el` に書いた `search-lambda` の lambda、`:count-pattern-lambda`、`altodo-` で始まらない `:command` は、既定では実行しない。実行する場合は、`altodo-locals-code-policy` を `confirm`（ファイルの SHA-256 を承認したときだけ実行）または `allow`（常に実行）にする。`altodo-default-filter-patterns` に書いたコードは、従来どおり実行する
- 内部関数のうち、接頭辞のない `sidebar-*` を `altodo-sidebar--*` に改名した（`sidebar-display` は `altodo-sidebar--display`）。互換用の別名はない
- 組み込みの自己テスト関数（`altodo-run-full-test-suite` など）を削除した。テストは `test/` の ERT に統一した
- 存在しない日付（`2026-02-30` など）を日付として扱わない。色付けは通常の日付の face になり、日付条件に一致しない
- `:face-rules` の演算子は、`<`、`>`、`<=`、`>=`、`=`、`/=` だけを評価する
- 完了・廃止したタスクの移動の単位を、子孫を含むサブツリーにした（`altodo-move-unit` の既定は `subtree`）。子孫に未完了のタスクがあるときは移動しない。一括移動と自動移動は、親のないタスクだけを対象にする。従来の動作は、`altodo-move-unit` を `line` にするか、`C-c C-t D`（`altodo-move-done-task-alone`）で使える
- dynamic フィルタの `:limit 0` を、無制限にした（従来は 0 行になった）。`:limit nil` と同じ扱いである
- DSL の `heading:REGEXP` は、正規表現として、見出しの文字列の中から探す（従来は、状態によって、部分文字列または先頭一致になっていた）。同じ文字列の見出しが複数あるときは、すべてを対象にする。`C++` のように特殊文字を含む指定は、`C\+\+` に直す
- `#seq-tasks` の子は、すぐ上の兄弟が完了・廃止でない間だけ blocked になる（従来は、前にある兄弟のどれかが未完了なら blocked だった）。`#seq-tasks` を持つ親は、blocked の表示にならない
- 期日（`-> DATE`）と開始日（`DATE ->`）の認識を、色付け、絞り込み、カレンダー、日付入力で統一した。対象の行はタスク行、`///` コメント行、見出しで、複数行コメントとコードブロックの中は対象外。日付と矢印の前後に空白が要る（従来、絞り込みは `a->2026-01-01` なども日付として扱った）
- 効果のなかった設定 `altodo-font-lock-maximum-decoration`、`altodo-move-single-line-comments-manually`、`altodo-sidebar-buffer-name`、`altodo-sidebar-auto-resize` を削除した
- `altodo-insert-id-format` の `uuid` と `base62` は、RFC 9562 の UUIDv7（先頭 48 ビットがミリ秒の Unix 時刻）を生成する。従来の ID は有効だが、新しい ID とは時刻順に並ばない
- `altodo-week-start-day` の既定を、月曜日（1）から日曜日（0）に変えた。サイドバーのカレンダー、日付入力のカレンダー、日付条件 `this-week` の範囲が、日曜日始まりになる。月曜日始まりにするには、`altodo-week-start-day` を `1` にする。値が `nil` のときの週の開始日も、日曜日である
- デバッグ機構を作り直した。`debug-helper.el`、`altodo-debug-mode`、`altodo-debug-log-file`、`altodo-debug-log-to-messages`、`altodo-debug-enable`、`altodo-debug-disable`、`altodo-debug-add-function`、`altodo-debug-remove-function`、`altodo-debug-clear-log`、`altodo-debug-view-log` を削除した。`altodo-debug-mode` が非 nil のとき `message` を全体で再定義する処理も削除した。代わりに、任意のファイル `altodo-debug.el` の調査用のコマンドを使う
- `altodo-done-tag-datetime-format` を指定したとき、`#done` の値は書式の結果だけになる（従来は時差が付いた）。結果に空白があるときは、二重引用符で囲む
- `:count-exclude-others nil` を指定したとき、タスク行以外も数える（従来は指定が無視された）
- 保存時に、サイドバーが表示されていなければ、サイドバーを再描画しない（表示するときに描画する）
- `C-c C-a`、`M-RET`、`RET`（タスク行・`///` 行）は、そのタスクの複数行コメントと子孫のタスクの後ろにタスクを追加する（従来は、次の行に挿入し、子や複数行コメントを新しいタスクの下に押しのけた）。`RET` は、行の途中でも行を分割しない。`M-RET` は、最後の子として追加する
- `C-c C-f 1`、`2`、`3` は、既に同じ優先度の行では優先度を外す（従来は変わらなかった。スターフラグのトグルと同じ動作）
- `C-c C-t @`（進行中）と `C-c C-t w`（待機）は、`#done` タグを削除する（従来は残った）
- `M-<right>`、`M-<left>` は、タスク行・`///` 行の複数行コメントを一緒に動かす（従来は、コメントが取り残され、前のタスクに付いた）。子タスクは動かさない（この動作は、ユーザの確認待ちである。`project.altodo` の T20261024-14）
- フェンス付きコードブロックの中の行に、状態の変更コマンドを実行しても、行を変更しない
- 特殊タグ名に `seq-tasks` を加えた。`#idea` のように特殊タグ名で始まるタグは、特殊タグの色にならない
- `///` 行のスターフラグと優先度フラグに色が付く。インラインコードの中の日付とタグには色が付かない。複数行コメントでなく、通常の段落の `@name` には人の色が付かない。`#dep:` の前に空白が必要である
- 顔 `altodo-flag-priority-face` と `altodo-flag-priority-text-face` を廃止した（旧名は、`altodo-flag-priority1-face` と `altodo-flag-priority1-text-face` の別名として残る）
- markdown-mode 2.6 以上を必要とする（`Package-Requires`）


### 追加

- DSL の拡張: 優先度段階フィルタ `priority:SPEC`（`1`〜`3`・`>=2` 等）、完了日フィルタ `done-date:CONDITION`、過去 N 日以内の日付条件 `recent:N`、および括弧付き論理式構文（例: `(open or progress) and text:"a, b"`、`not` > `and` > `or`、ネスト上限 64、従来 `and:`/`or:`/`not:` 構文との後方互換）を追加した
- `:display-context` に `parents`（一致タスクとその全祖先タスク・包含見出しを表示、既定では複数行コメント省略）を追加した
- `altodo-move-include-cancelled-without-done`（既定 `nil`: `altodo-move-after-days` 設定時も `#done` なしの廃止タスク `[~]` を移動対象に含める設定）を追加した
- `#done` の ISO 8601 時差表記で `±HH` オフセットおよび任意桁小数秒に対応し、`altodo--mask-inline-code` を直前奇数 `\` エスケープ対応の `O(L)` 実装へ高速化した
- 複数行コメント内のフェンス付きコードブロック（同じインデントで開始する `` ``` `` / `~~~`）について、対応する終了フェンスまで深いインデント行・0 文字空行・状態マーク行を含めて複数行コメントとして継続する規則を仕様および実装へ追加した
- 一括移動（`altodo-move-all-done-tasks`）で、移動対象をすべて収集してから done ファイルへ 1 回で原子的に書き込むよう最適化した
- 変異テスト実行スクリプト（`scripts/mutate-elisp.py`）を追加した
- 調査用のコマンド（`altodo-debug.el`）: 行の診断（`altodo-debug-describe-line`）、DSL パターンの診断（`altodo-debug-explain-pattern`）、関数の追跡（`altodo-debug-trace`）、性能の測定（`altodo-debug-profile`）、不具合の報告用の情報（`altodo-debug-report`）。バッチ用に `scripts/debug-line.sh` と `scripts/debug-pattern.sh`。`doc/debug.md` を参照
- `altodo-filter-by-pattern`: DSL パターンに一致する行だけを表示する。`altodo-filter-show-*` は、DSL を使う実装に統一した（`altodo-filter-show-overdue` が `altodo-date-format` に依存しなくなった）
- `altodo-sidebar-focus-after-activation` を実装した。非 nil のとき、サイドバーでフィルタを選んだ後に、ソースのウィンドウへフォーカスを移す
- フォントロックの所要時間を測る `scripts/bench-fontlock.sh`
- スターフラグ（`+`）と優先度フラグ（`!`〜`!!!`）を同じ行で併用できる
- `altodo-locals-code-policy`、`altodo-trusted-locals`
- 見出しジャンプ: `altodo-filter-patterns` の `:type dynamic` に `:dynamic-type "heading"` を追加した。見出しを選ぶと、ソースのバッファの見出しの行へカーソルを移して、上端付近に表示する（絞り込みは変えない。見出しが非表示なら絞り込みを解除する）。`:level`、`:limit`（`0` または `nil` で無制限）、`:indent-by-level`（`t`、整数、`nil`）、`:title` の `%s`、`%l`、`%n`（見出しごとの未完了のタスク数）を指定できる。既定のパターンの `People` の後ろに、`Headings` グループを加えた
- サイドバーの既定のパターン（`altodo-default-filter-patterns`）の先頭に、月のカレンダー（`calendar`）を加えた。サイドバーの幅が足りないとき（既定の幅は、フレームの 20%）は、注記を表示する。カレンダーが不要なときは、`altodo-default-filter-patterns` から、`:type calendar` の行を除く
- 一覧（`agenda`）の曜日の名前は、`altodo-calendar-day-names` を既定から変更したとき、その名前になる（既定のままのときは、従来どおり `Tue` など）
- サイドバーの `calendar`（月のカレンダー）と `agenda`（日ごとの一覧）のエントリ。期日と開始日のあるタスクの数を、face とボタンで示し、日を選ぶとその日のタスクで絞り込む。土日と祝日（既定は日本の国民の祝日）、今日、期日（赤い背景）、開始日（青い背景）、期日が多い日、期限超過を、`altodo-calendar` グループの face で示す。曜日・月の名前、見出しの書式、`<` `>` の表示、祝日の関数、期日と開始日の優先を、オプションで変更できる。一覧（`agenda`）の日付の書式（`altodo-date-format` に合わせる、`#done` の書式に合わせる、または独自の書式）、曜日の表示、「Today」「Tomorrow」「Overdue」の文字列、ラベルの後ろの改行は、エントリのプロパティ（`:date-format`、`:show-weekday`、`:today-label`、`:tomorrow-label`、`:overdue-label`、`:label-newline`）で指定する
- ミニカレンダーのライブラリ `altodo-calendar.el`（`calendar` だけに依存）。altodo.el と同じディレクトリに置く。`altodo-calendar-insert`、`altodo-calendar-japanese-holiday`、`altodo-calendar-emacs-holiday`
- 日付の入力: `C-c C-e d`（`altodo-select-due-calendar`）と `C-c C-e s`（`altodo-select-start-calendar`）でカレンダーのウィンドウから期日・開始日を選ぶ。`altodo-input-due-date` と `altodo-input-start-date` でミニバッファから入力する
- サイドバーのヘルプ: `?` または `h`（`altodo-sidebar-help`）でキーバインドを表示する
- `altodo-move-after-days`: 一括移動と自動移動で、`#done` タグの日付が N 日以上前のタスクだけを移動する
- DSL のパターンを追加した: `state-any`、`has-any-flag`、`has-any-tag`、`has-all-tags`、`has-any-person`（複数の値。値は、カンマまたは `|` で区切る）、`task`、`comment`、`multiline-comment`、`heading`、`empty-line`、`any-line`
- `#group-start`、`#group-due` を仕様書に追加した
- done ファイルを開いているバッファがあるときは、そのバッファに追記する
- 自動移動で、あるバッファの移動に失敗しても、他のバッファの移動を続ける。読み取り専用のバッファは、メッセージを表示して飛ばす
- 開発用スクリプト（`scripts/`）: Emacs の導入、テスト、lint、ベンチマーク、ドキュメントの名前の確認、ローカル CI
- テストの一覧（`test/INDEX.md`）、共通のヘルパー、サンプルファイルの検証テスト


### 変更

- `parent-task-regexp:` と `root-task-regexp:` を、バッファの 1 回の走査で求める。親のないインデント付きタスク 5000 行で 57 秒かかっていたのが 0.1 秒以下になった
- `altodo-sidebar-size`（`.altodo-locals.el` の同名の設定を含む）を反映する。1 未満はフレームに対する比率、1 以上は桁数（上下は行数）である。従来は、どの値でも幅が Emacs の既定（フレーム幅の 4 分の 1）だった
- `altodo-sidebar-position` に `above`、`below` を指定できる（従来はエラーになった）
- `:dynamic-type` に、`"person"` のほかに、シンボル `person` も指定できる
- `heading:REGEXP` と `:display-context` が、Setext 見出しを扱う（従来は ATX 見出しだけだった）
- `start-date:tomorrow` を使える
- モードラインの `[AND]`、`[OR]` のクリックは、複数選択を残して絞り込み直す（`C-c C-t` と同じ。従来は、フィルタを全て解除した）
- サイドバーで `s` を押したとき、`search-simple` と `search-lambda` 以外のエントリ（`command` など）は選べない（従来は選ぶと全行が非表示になった）
- 描画できないエントリ（数える lambda がエラーを出す、`:nest` が整数でない、など）は、メッセージを 1 回表示して除く。他のエントリは描画する（従来は、サイドバー全体が描画されなかった）
- 動的フィルタの `:sort-by "count"` で件数が同じ値は、名前の昇順に並べる
- 空の引数の論理演算（`and:`）のメッセージを、内部のエラーから `The logic operator has no operands` に変えた
- README に、サイドバーの動作とフィルタのコマンドを追加した
- サイドバーの動的フィルタ（`:type dynamic`）と見出しの展開は、`:face-rules`、`:count-face-rules`、`:count-exclude-others`、`:display-context`、`:multiline-comment` など、展開に使わないプロパティを展開後のエントリに引き継ぐ（従来は `:face`、`:face-count`、`:count-format` だけだった）。見出しの `:face-rules` は、見出しの未完了のタスク数で評価する
- `:face`、`:face-count`、`:face-rules` と `:count-face-rules` の値に、face 名、face 名のリスト、plist（`(:foreground "red")`）、defface 形式（`((t (:foreground "red")))`）を指定できる。従来の `:face` は、plist を無視した
- 書式が不正な `:face-rules`、`:count-face-rules` の規則は、その規則だけを無視して、メッセージを 1 回表示する（従来は、サイドバー全体が描画されなかった）
- `:face-rules` に使うカウントは、複数選択のとき、タイトルの `%n` と同じ（結合した predicate を適用した）値になる。`%n` のないタイトルでも同じである
- サイドバーのクリックの処理時間を短縮した。1 回のクリックで描画が 2 回起きていたのを 1 回にし、バッファが変わらない間は、エントリのカウントを再利用する。5000 行、既定のパターンで、約 1.4 秒から約 0.2 秒（2 回目以降）になった
- サイドバーのバッファを、`special-mode` から派生したメジャーモード `altodo-sidebar-mode` にした。`special-mode` のキー割り当ても使える
- 既定のパターンの期限のエントリ（"Open and Over Due" など）を、`lambda` から DSL のパターンに変えた。表示と件数は同じである
- 既定のパターンの「`Star (+)`」から `:count-face-rules` を外した（件数が 5 以上で `error`、1 以上で `warning` の色にしていた）。「`Priority (!)`」と同じく、件数に色を付けない
- 内部の整理: 使われていない関数（旧い絞り込みの部品、行番号の計算、重複したマッチャーなど約 20 件）と、古いコメント（存在しないファイルへの参照、開発工程の名前）を削除した。キーマップの 24 個の `lambda` と、状態を設定する 5 つのコマンドの重複を整理した
- 複数行コメントの判定を、仕様（直前のタスク行・`///` 行のインデント + 4 スペース）どおりにした。深いインデントの行や、完全な空行（0 文字）で終わる
- フィルタの処理時間を短縮した。10,000 行（`tag:work`、表示コンテキストあり）で 2.99 秒から 0.36 秒になった。行数の上限（10,000 行）を撤廃した
- 設定ファイルの構文エラー、alist でない内容、不正なエントリは、警告を表示して使わない。同じ警告は、ファイルを更新するごとに 1 回だけ表示する
- done ファイルは、一時ファイルに書いてから置き換える。読み取り専用のバッファや、書き込めない done ファイルでは、何も移動せずにエラーにする
- フィルタの述語がエラーを出したときは、フィルタを解除する
- `altodo-auto-move-interval` は、正の数だけを受け付ける
- `scripts/bench-fontlock.sh` が、1 行を編集した後の再色付けの時間（edit-ms）も測る。標本に、空行が少なく `///` 行が連続する `contiguous` を加えた
- 設定 `altodo-inline-code-cache`（既定 `t`）。`nil` にすると、色付けでインラインコードの探索を markdown-mode に任せる
- 日付の差は、暦の日数で数える。夏時間の切替日も 1 日として数える


### 修正

- `altodo-mode` バッファ内の `markdown-mode` wiki リンク（例: `[[.claude/memo/.../memo.md]]`）で遷移先ファイル名に `.altodo` が自動付与される不具合を修正した。拡張子の有無にかかわらず記載どおりのパスで開き、遷移先ファイルの自動判定されたメジャーモードを維持する（通常の `markdown-mode` バッファの動作は変更しない）
- タスク行などではない行に `#` で始まる候補が 1000 個を超えると、その後ろのタグと担当者に色が付かない（`altodo--tag-matcher`、`altodo--tag-with-value-matcher`、`altodo--person-tag-matcher` の繰り返し回数の上限を外した）
- 部分的な色付け（スクロール、編集）の結果が、全体の色付けと食い違い、フェンス付きコードブロックの色が戻らないことがある。色付けした範囲を jit-lock に返し、色の復元もその範囲で行う。ランダムな文書 2500 件で、部分色付けが全体の色付けと一致する割合が 44% から 91% になった
- フェンスの記号（```、`~~~`）も YAML の区切り（`---`）もないバッファで、フェンス内の判定が色付けの時間の約 2 割を占めていた。markdown-mode への問い合わせを省いた
- `#dep:` を含まない領域の色付けが、失敗する検索を最大 1000 回繰り返し、大きなファイルのスクロールで Emacs が数秒間固まる。`#dep:` が 1 つもない 2600 行のバッファで、全体の色付けが 2.1 秒から 0.18 秒になった（`altodo--dep-tag-matcher`）
- `:display-context all` が、複数行コメントの次の行（マッチしない行）も表示する不具合を直した
- `search-lambda` のエントリをクリックしたとき、複数選択が解除されない不具合を直した。`:display-context` も適用する
- `altodo-filter-by-pattern` と `altodo-filter-show-*` を実行したとき、サイドバーの選択（色）が実際のフィルタと食い違う不具合を直した。サイドバーの選択を解除して、描画し直す
- サイドバーの `c` が、ソースのバッファのフィルタを解除しない不具合を直した
- サイドバーを非表示にして再表示したとき、複数選択のカウントが全体の数に戻る不具合を直した
- `C-c C-v f c`、`C-c C-v s t`、`C-c C-v s r` が、見出しや通常の文章の行では動かず、Markdown のコマンドに回っていた。どの行でも動く
- フォントロックの時間が行数の 2 乗になり、5000 行のバッファ全体の色付けに 53 秒かかる
- `#done` の書式を指定したとき、時差が付く、または空白で値が切れる
- 完了ファイルへの移動で、`# Work` のタスクが `# Workshop` の下に入る
- `.altodo-locals.el` の読み取りで `read-eval` を無効にした
- 人（`@name`）の誤検知。`https://example.com/test@hogefuge` や `john@example.com` のように、行頭でも空白の後ろでもない `@` を、dynamic フィルタの person、`person:NAME` のパターン、`altodo-filter-show-person` が人として扱っていた
- `this-week` と `this-month` の日付条件の境界（週開始日の設定、月末日）
- `altodo-date-format` が `%Y-%m-%d` 以外のとき、`today`、`overdue`、`this-week` などの相対的な条件が誤った結果になる
- ハイフンを含む `#id` の前方一致（`#id:T1` が `#id:T1-2` に一致する）。`altodo-goto-dependency` が `#id:A1` を `#id:A` の移動先にする
- 夏時間のあるタイムゾーンで、日付が 01:00 に符号化される
- 状態のトグル（`altodo-toggle-comment`）で空白が二重になり、インデントを失う
- TAB でタスクを動かしたときに、複数行コメントが付いてこない。通常のテキスト行で TAB を押すと無限再帰になる。`indent-tabs-mode` により TAB が挿入される
- `altodo--filter-lines` で、複数行コメントの非表示（`show-multiline-comment` に `nil`）を指定できない
- サイドバーで、フィルタ未選択のときの AND/OR の切り替えと、`nil` の項目の選択がエラーになる
- `#seq-tasks` のタグを、タグ名の一部（`#seq-tasks-x` など）にも誤って一致させる
- 未使用の `altodo--update-seq-tasks-status`（未定義の `font-lock-fontify-line` を呼ぶ）を削除した
- docstring、バイトコンパイル、checkdoc、package-lint の警告を解消した（package-lint は 17 件から 5 件）
