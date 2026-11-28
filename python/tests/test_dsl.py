"""altodo_lib.dsl の単体テスト。"""

from __future__ import annotations

import sys
import unittest
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from altodo import (
    CliUsageError,
    CombineMode,
    DisplayContext,
    DslSyntaxError,
    FilterConfig,
    MultilineMode,
    TaskState,
    _unquote_single_arg,
    combine_predicates,
    compile_dsl,
    compile_single_pattern,
    compute_display_lines,
    count_by_group,
    count_matches,
    format_output_lines,
    is_expression_syntax,
    match_document_lines,
    parse_document,
    parse_state_option,
    parse_today_option,
    split_legacy_logic_args,
    validate_count_by,
    validate_week_start,
)

TODAY = date(2026, 10, 10)  # 土曜日 (weekday=5, sun-based=6)
CFG = FilterConfig(today=TODAY)


class TestSimpleAndArgPatterns(unittest.TestCase):
    """全 14 単純パターンおよび全 19 引数付きパターンのテスト。"""

    def test_all_14_simple_patterns(self) -> None:
        lines = [
            "# Title",
            "",
            "[ ] ! + open star prio",
            "    detail line",
            "[@] progress",
            "[w] waiting",
            "[x] done",
            "[~] cancelled",
            "/// !! + comment star prio",
            "plain text",
        ]
        doc = parse_document(lines)
        expected = {
            "open": [2],
            "progress": [4],
            "waiting": [5],
            "done": [6],
            "cancelled": [7],
            "priority": [2, 8],  # #4: タスク行と /// 行の双方
            "star": [2, 8],
            "has-multiline-comment": [2],
            "task": [2, 4, 5, 6, 7],
            "comment": [8],
            "multiline-comment": [3],
            "heading": [0],
            "empty-line": [1],
            "any-line": list(range(len(lines))),
        }
        for pat, want in expected.items():
            pred = compile_dsl(pat, CFG)
            self.assertEqual(match_document_lines(doc, pred), want, f"pattern={pat}")

    def test_priority_level_pattern(self) -> None:
        lines = [
            "[ ] no prio",
            "[ ] ! p1",
            "[ ] !! p2",
            "[ ] !!! p3",
            "[ ] !!!! p3cap",
            "/// !! comment p2",
            "# !! heading ignored",
        ]
        doc = parse_document(lines)
        self.assertEqual(match_document_lines(doc, compile_dsl("priority:1", CFG)), [1])
        self.assertEqual(match_document_lines(doc, compile_dsl("priority:=2", CFG)), [2, 5])
        self.assertEqual(match_document_lines(doc, compile_dsl("priority:>1", CFG)), [2, 3, 4, 5])
        self.assertEqual(match_document_lines(doc, compile_dsl("priority:>=2", CFG)), [2, 3, 4, 5])
        self.assertEqual(match_document_lines(doc, compile_dsl("priority:<3", CFG)), [1, 2, 5])
        self.assertEqual(match_document_lines(doc, compile_dsl("priority:<=2", CFG)), [1, 2, 5])

        for bad in ("priority:0", "priority:4", "priority:>=4", "priority:!=2", "priority:"):
            with self.assertRaises(DslSyntaxError, msg=bad):
                compile_dsl(bad, CFG)

    def test_tag_person_text_regexp_level_heading(self) -> None:
        lines = [
            "# Work",
            "[ ] Alpha task #Work #prio:high @Alice",
            "    [ ] Child beta #dev @bob",
            "    /// Note gamma #dev",
            "        mlc delta",
            "Personal",
            "========",
            "[ ] Home #home",
        ]
        doc = parse_document(lines)
        self.assertEqual(match_document_lines(doc, compile_dsl("tag:work", CFG)), [1])
        self.assertEqual(match_document_lines(doc, compile_dsl("tag:#prio:high", CFG)), [1])
        self.assertEqual(match_document_lines(doc, compile_dsl("tag:prio:HIGH", CFG)), [])
        self.assertEqual(match_document_lines(doc, compile_dsl("person:alice", CFG)), [1])
        self.assertEqual(match_document_lines(doc, compile_dsl("person:@BOB", CFG)), [2])
        self.assertEqual(match_document_lines(doc, compile_dsl("text:alpha", CFG)), [1])
        self.assertEqual(
            match_document_lines(
                doc, compile_dsl("text:alpha", FilterConfig(today=TODAY, case_sensitive=True))
            ),
            [],
        )
        # case_sensitive=True でも見出し（非タスク・非 ///）には一致しない
        doc_cs = parse_document(["# Alpha", "[ ] Alpha"])
        self.assertEqual(
            match_document_lines(
                doc_cs,
                compile_dsl("text:Alpha", FilterConfig(today=TODAY, case_sensitive=True)),
            ),
            [1],
        )
        self.assertEqual(match_document_lines(doc, compile_dsl("regexp:beta|gamma", CFG)), [2, 3])
        self.assertEqual(match_document_lines(doc, compile_dsl("level:0", CFG)), [0, 1, 5, 6, 7])
        self.assertEqual(match_document_lines(doc, compile_dsl("level:1", CFG)), [2, 3])
        self.assertEqual(match_document_lines(doc, compile_dsl("level:2", CFG)), [4])
        # heading: ATX & Setext、タスク・///・複数行コメントのみ
        self.assertEqual(match_document_lines(doc, compile_dsl("heading:^Work$", CFG)), [1, 2, 3, 4])
        self.assertEqual(match_document_lines(doc, compile_dsl("heading:Personal", CFG)), [7])

        for bad in ("level:-1", "level:abc", "regexp:[unclosed", "heading:(bad", "tag:", "person:", "text:"):
            with self.assertRaises(DslSyntaxError, msg=bad):
                compile_dsl(bad, CFG)

    def test_tag_value_patterns(self) -> None:
        lines = [
            '[ ] a #owner:"john doe" #score:10',
            "[ ] b #owner:alice #score:5 #other:999",
            "[ ] c #owner:bob #score:NaN #score",
            "[ ] d #score:notnum #owner:(partial",
        ]
        doc = parse_document(lines)
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:owner john doe", CFG)), [0]
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:owner (partial", CFG)), [3]
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:owner (alice bob)", CFG)), [1, 2]
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:score (> 5)", CFG)), [0]
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:score (>= 5)", CFG)), [0, 1]
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:score (= 5)", CFG)), [1]
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:score (< 10)", CFG)), [1]
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("tag-value:score (<= 10)", CFG)), [0, 1]
        )

        for bad in (
            "tag-value:onlykey",
            "tag-value: leading_space",
            "tag-value:score ()",
            "tag-value:score (!= 5)",
            "tag-value:score (> NaN)",
            "tag-value:score (> inf)",
            "tag-value:score (> -inf)",
            "tag-value:score (> abc)",
        ):
            with self.assertRaises(DslSyntaxError, msg=bad):
                compile_dsl(bad, CFG)

    def test_multi_value_and_hierarchy_and_mlc_patterns(self) -> None:
        lines = [
            "[ ] ! Project X root #a #b @alice",
            "    [w] + child task #a @bob",
            "        secret keyword here",
            "    /// child note",
            "# Next Section",
            "    [~] orphan under heading",
        ]
        doc = parse_document(lines)
        self.assertEqual(match_document_lines(doc, compile_dsl("state-any:open,waiting", CFG)), [0, 1])
        self.assertEqual(match_document_lines(doc, compile_dsl("state-any:waiting|cancelled", CFG)), [1, 5])
        self.assertEqual(match_document_lines(doc, compile_dsl("has-any-flag:star,priority", CFG)), [0, 1])
        self.assertEqual(match_document_lines(doc, compile_dsl("has-any-flag:priority", CFG)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("has-any-flag:star", CFG)), [1])
        self.assertEqual(match_document_lines(doc, compile_dsl("has-any-tag:b|c", CFG)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("has-all-tags:a,b", CFG)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("has-any-person:alice,bob", CFG)), [0, 1])
        self.assertEqual(match_document_lines(doc, compile_dsl("parent-task-regexp:Project X", CFG)), [0, 1, 3])
        self.assertEqual(match_document_lines(doc, compile_dsl("root-task-regexp:Project X", CFG)), [0, 1, 2, 3])
        self.assertEqual(match_document_lines(doc, compile_dsl("multiline-comment-contains:secret", CFG)), [1])
        self.assertEqual(match_document_lines(doc, compile_dsl("multiline-comment-contains:nomatch", CFG)), [])

        for bad in ("state-any:unknown", "state-any:   ", "has-any-flag:unknown", "has-any-tag:", "has-all-tags:a,,b"):
            with self.assertRaises(DslSyntaxError, msg=bad):
                compile_dsl(bad, CFG)

    def test_date_conditions_due_start_done(self) -> None:
        # 基準日: 2026-10-07 (水曜日, sun-based=3)
        ref = date(2026, 10, 7)
        cfg_sun = FilterConfig(today=ref, week_start=0)  # 週末 = 土曜 10/10 (+3日)
        cfg_mon = FilterConfig(today=ref, week_start=1)  # 週末 = 日曜 10/11 (+4日)
        lines = [
            "[ ] past 2026-10-04 -> 2026-10-05",
            "[ ] today 2026-10-07 -> 2026-10-07",
            "[ ] tomorrow 2026-10-08 -> 2026-10-08",
            "[ ] sun_end -> 2026-10-11",
            "[ ] month_end -> 2026-10-31",
            "[ ] next_month -> 2026-11-01",
            "[x] done_past #done:2026-10-04",
            "[x] done_today #done:2026-10-07T09:00:00+09:00",
            "# Heading -> 2026-10-07",  # 見出しは対象外
        ]
        doc = parse_document(lines)

        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:overdue", cfg_sun)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:today", cfg_sun)), [1])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:tomorrow", cfg_sun)), [2])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:this-week", cfg_sun)), [1, 2])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:this-week", cfg_mon)), [1, 2, 3])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:this-month", cfg_sun)), [1, 2, 3, 4])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:within:1", cfg_sun)), [1, 2])
        # 巨大整数でもオーバーフローしない
        self.assertEqual(
            match_document_lines(doc, compile_dsl("due-date:within:99999999999999", cfg_sun)),
            [1, 2, 3, 4, 5],
        )
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:past:2", cfg_sun)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:2026-10-08", cfg_sun)), [2])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:before:2026-10-07", cfg_sun)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:after:2026-10-31", cfg_sun)), [5])
        self.assertEqual(
            match_document_lines(doc, compile_dsl("due-date:between:2026-10-07:2026-10-11", cfg_sun)),
            [1, 2, 3],
        )
        # between の同日境界（START == END は有効）
        self.assertEqual(
            match_document_lines(doc, compile_dsl("due-date:between:2026-10-07:2026-10-07", cfg_sun)),
            [1],
        )

        # start-date 固有条件
        self.assertEqual(match_document_lines(doc, compile_dsl("start-date:passed", cfg_sun)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("start-date:not-yet", cfg_sun)), [2])

        # done-date 条件（#11: recent:N 直近 N 日以内）
        self.assertEqual(match_document_lines(doc, compile_dsl("done-date:passed", cfg_sun)), [6])
        self.assertEqual(match_document_lines(doc, compile_dsl("done-date:today", cfg_sun)), [7])
        self.assertEqual(match_document_lines(doc, compile_dsl("done-date:past:3", cfg_sun)), [6])
        self.assertEqual(match_document_lines(doc, compile_dsl("done-date:recent:0", cfg_sun)), [7])
        self.assertEqual(match_document_lines(doc, compile_dsl("done-date:recent:2", cfg_sun)), [7])
        self.assertEqual(match_document_lines(doc, compile_dsl("done-date:recent:3", cfg_sun)), [6, 7])
        # 未来日付は recent:N に一致しない
        self.assertEqual(match_document_lines(doc, compile_dsl("due-date:recent:2", cfg_sun)), [0, 1])

        # 異常系（Q7: START > END、存在しない日付、種別外条件）
        for bad in (
            "due-date:between:2026-10-10:2026-10-01",
            "due-date:between:2026-10-01:2026-02-30",
            "due-date:between:2026-02-30:2026-10-10",
            "due-date:2026-02-30",
            "due-date:before:2025-02-29",
            "due-date:passed",
            "start-date:overdue",
            "done-date:overdue",
            "done-date:not-yet",
            "due-date:within:-1",
            "due-date:past:abc",
        ):
            with self.assertRaises(DslSyntaxError, msg=bad):
                compile_dsl(bad, cfg_sun)


class TestLogicAndExpressions(unittest.TestCase):
    """レガシー論理演算と括弧付き論理式構文のテスト。"""

    def test_legacy_logic_and_errors(self) -> None:
        lines = [
            "[ ] ! open prio #a",
            "[@] progress #b",
            "[x] done #a",
        ]
        doc = parse_document(lines)
        self.assertEqual(match_document_lines(doc, compile_dsl("and:open,priority", CFG)), [0])
        self.assertEqual(match_document_lines(doc, compile_dsl("or:open,progress", CFG)), [0, 1])
        self.assertEqual(match_document_lines(doc, compile_dsl("not:done", CFG)), [0, 1])
        # ネスト分割互換（スペース後のネスト演算子・引数途中の "and:" 非誤認）
        self.assertEqual(
            split_legacy_logic_args("and:open,tag:a, and:progress,tag:b"),
            ["and:open,tag:a", "and:progress,tag:b"],
        )
        self.assertEqual(
            split_legacy_logic_args("text:band:x,open"),
            ["text:band:x", "open"],
        )
        self.assertEqual(
            match_document_lines(
                doc, compile_dsl("or:and:open,tag:a,and:progress,tag:b", CFG)
            ),
            [0, 1],
        )

        # レガシー論理演算の深さ上限 64 OK / 65 エラー
        leg_64 = "not:" * 64 + "open"
        self.assertEqual(match_document_lines(doc, compile_dsl(leg_64, CFG)), [0])
        leg_65 = "not:" * 65 + "open"
        with self.assertRaises(DslSyntaxError):
            compile_dsl(leg_65, CFG)

        # Q7: not: の複数引数、空オペランド、大文字演算子はエラー
        for bad in (
            "not:open,done",
            "and:",
            "and:open,",
            "and:open,,priority",
            "AND:open,priority",
            "Open",
        ):
            with self.assertRaises(DslSyntaxError, msg=bad):
                compile_dsl(bad, CFG)

    def test_parenthesized_expressions_precedence_quotes_and_depth(self) -> None:
        lines = [
            "[ ] ! a, b #work",
            "[@] plain and simple #work",
            '[x] quote "x" and slash \\ #done:2026-10-10',
        ]
        doc = parse_document(lines)

        # 優先順位: not > and > or
        self.assertEqual(
            match_document_lines(doc, compile_dsl("open or progress and tag:work", CFG)),
            [0, 1],
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl("(open or progress) and not priority", CFG)),
            [1],
        )
        # クォート引数とエスケープ（単一クォートアトム EOF 境界を含む）
        self.assertEqual(
            match_document_lines(doc, compile_dsl('text:"a, b"', CFG)),
            [0],
        )
        self.assertEqual(
            match_document_lines(doc, compile_dsl('text:"a, b" and open', CFG)),
            [0],
        )
        self.assertEqual(
            match_document_lines(
                doc, compile_dsl(r'text:"quote \"x\" and slash \\" and done', CFG)
            ),
            [2],
        )
        # 自動判別: レガシーの空白含む単一パターンを壊さない・各種境界
        self.assertFalse(is_expression_syntax("open"))
        self.assertFalse(is_expression_syntax(":foo"))
        self.assertFalse(is_expression_syntax("text:plain and simple"))
        self.assertTrue(is_expression_syntax("tag:a)"))
        self.assertTrue(is_expression_syntax("tag:a("))
        self.assertEqual(
            match_document_lines(doc, compile_dsl("text:plain and simple", CFG)),
            [1],
        )
        self.assertFalse(is_expression_syntax("tag-value:score (> 5)"))

        # 深さ上限: 64 OK、65 エラー
        ok_64 = "(" * 64 + "open" + ")" * 64
        self.assertEqual(match_document_lines(doc, compile_dsl(ok_64, CFG)), [0])
        bad_65 = "(" * 65 + "open" + ")" * 65
        with self.assertRaises(DslSyntaxError):
            compile_dsl(bad_65, CFG)
        not_64 = "not " * 64 + "open"
        self.assertEqual(match_document_lines(doc, compile_dsl(not_64, CFG)), [0])
        not_65 = "not " * 65 + "open"
        with self.assertRaises(DslSyntaxError):
            compile_dsl(not_65, CFG)

        # 各種構文エラー
        for bad in (
            "(open",
            "open)",
            "()",
            "open and",
            "and open",
            "(tag:)",
            "open and tag:",
            'open and text:"unterminated',
            'open and text:"abc\\',
            r'(text:"bad\n")',
            r'(text:"trailing\)',
            'text:"a"extra and open',
            '(and:open,priority)',
        ):
            with self.assertRaises(DslSyntaxError, msg=bad):
                compile_dsl(bad, CFG)


class TestShortcutsAndDisplayContext(unittest.TestCase):
    """簡易オプション・表示コンテキスト・カウント・行番号のテスト。"""

    def test_state_and_helpers(self) -> None:
        self.assertEqual(
            parse_state_option("[ ],[@],waiting,x,~"),
            frozenset(
                {
                    TaskState.OPEN,
                    TaskState.PROGRESS,
                    TaskState.WAITING,
                    TaskState.DONE,
                    TaskState.CANCELLED,
                }
            ),
        )
        self.assertEqual(parse_state_option(" "), frozenset({TaskState.OPEN}))
        with self.assertRaises(CliUsageError):
            parse_state_option("invalid")
        with self.assertRaises(CliUsageError):
            combine_predicates([])
        with self.assertRaises(CliUsageError):
            parse_today_option("2026-02-30")
        with self.assertRaises(CliUsageError):
            validate_week_start(7)
        with self.assertRaises(CliUsageError):
            validate_week_start(True)  # type: ignore[arg-type]

        # combine_predicates: 単一 / AND / OR / invert
        doc_c = parse_document(["[ ] ! a", "[ ] b", "[x] ! c"])
        p_open = compile_dsl("open", CFG)
        p_prio = compile_dsl("priority", CFG)
        self.assertEqual(
            match_document_lines(doc_c, combine_predicates([p_open])),
            [0, 1],
        )
        self.assertEqual(
            match_document_lines(
                doc_c, combine_predicates([p_open, p_prio], mode=CombineMode.AND)
            ),
            [0],
        )
        self.assertEqual(
            match_document_lines(
                doc_c, combine_predicates([p_open, p_prio], mode=CombineMode.OR)
            ),
            [0, 1, 2],
        )
        self.assertEqual(
            match_document_lines(
                doc_c,
                combine_predicates([p_open, p_prio], mode=CombineMode.AND, invert=True),
            ),
            [1, 2],
        )

        # compile_single_pattern は空白・括弧を含む見出しを直接正規表現として扱う
        doc = parse_document(["# Work (v2)", "[ ] task"])
        pred = compile_single_pattern("heading", r"Work \(v2\)", CFG)
        self.assertEqual(match_document_lines(doc, pred), [1])

    def test_display_context_setext_collapse_and_line_numbers(self) -> None:
        lines = [
            "",
            "Main",
            "====",
            "",
            "",
            "[ ] matched task",
            "    mlc line 1",
            "[x] unmatched task",
            "",
            "## Sub",
            "",
            "[ ] second match",
        ]
        doc = parse_document(lines)
        matched = [5, 11]

        # none
        self.assertEqual(
            compute_display_lines(doc, matched, context=DisplayContext.NONE),
            [5, 11],
        )
        self.assertEqual(
            compute_display_lines(
                doc,
                matched,
                context=DisplayContext.NONE,
                multiline_mode=MultilineMode.SHOW,
            ),
            [5, 6, 11],
        )

        # heading-only: 先頭空行なし、Setext 題+下線、空行圧縮、複数行コメントなし
        ho = compute_display_lines(
            doc, matched, context=DisplayContext.HEADING_ONLY
        )
        self.assertEqual(ho, [1, 2, 3, 5, 8, 9, 10, 11])

        # all: 複数行コメント含む（hide で抑制可能）
        all_lines = compute_display_lines(
            doc, matched, context=DisplayContext.ALL
        )
        self.assertEqual(all_lines, [1, 2, 3, 5, 6, 8, 9, 10, 11])
        all_hide = compute_display_lines(
            doc,
            matched,
            context=DisplayContext.ALL,
            multiline_mode=MultilineMode.HIDE,
        )
        self.assertEqual(all_hide, [1, 2, 3, 5, 8, 9, 10, 11])

        # -n 実 1 始まり行番号
        formatted = format_output_lines(doc, [1, 2, 5], line_numbers=True)
        self.assertEqual(formatted, "2:Main\n3:====\n6:[ ] matched task\n")

        # --count と --count-include-others
        self.assertEqual(count_matches(doc, [1, 5, 6]), 1)
        self.assertEqual(count_matches(doc, [1, 5, 6], include_others=True), 3)

        # 1 行目見出し＋末尾空行（負添字 -1 を誤追加しない）＆ all では連続空行を圧縮しない
        doc_edge = parse_document(["# Top", "", "", "[ ] item", ""])
        self.assertEqual(
            compute_display_lines(doc_edge, [3], context=DisplayContext.HEADING_ONLY),
            [0, 1, 3],
        )
        self.assertEqual(
            compute_display_lines(
                doc_edge, [1, 2, 3], context=DisplayContext.ALL
            ),
            [0, 1, 2, 3],
        )
        self.assertEqual(
            compute_display_lines(
                doc_edge, [1, 2, 3], context=DisplayContext.HEADING_ONLY
            ),
            [0, 1, 3],
        )
        # 見出し直前が非空行のときは誤って出力に含めない・先頭空行自体がマッチなら保持する
        doc_tight = parse_document(["", "[ ] unmatched", "# Sec2", "[ ] matched"])
        self.assertEqual(
            compute_display_lines(doc_tight, [3], context=DisplayContext.HEADING_ONLY),
            [2, 3],
        )
        self.assertEqual(
            compute_display_lines(doc_tight, [0, 3], context=DisplayContext.HEADING_ONLY),
            [0, 2, 3],
        )

        # #17: --context parents は祖先タスク行も表示コンテキストへ含める
        doc_par = parse_document(
            [
                "# Proj",
                "[ ] root",
                "    [ ] child",
                "        [@] grandchild",
                "    [ ] sibling",
            ]
        )
        self.assertEqual(
            compute_display_lines(doc_par, [3], context=DisplayContext.PARENTS),
            [0, 1, 2, 3],
        )

    def test_single_arg_unquoting_and_count_by(self) -> None:
        # N4: 単独指定の kind:"..." 引用符解除と境界
        self.assertEqual(_unquote_single_arg('"u1"'), "u1")
        self.assertEqual(_unquote_single_arg('""'), "")
        self.assertEqual(_unquote_single_arg('"'), '"')
        self.assertEqual(_unquote_single_arg('"unclosed'), '"unclosed')
        self.assertEqual(_unquote_single_arg('"a" "b"'), '"a" "b"')
        self.assertEqual(_unquote_single_arg(r'"say \"hi\" \\"'), 'say "hi" \\')
        with self.assertRaises(DslSyntaxError):
            _unquote_single_arg(r'"bad\["')
        with self.assertRaises(DslSyntaxError):
            _unquote_single_arg('"trailing\\"')

        doc_q = parse_document(
            [
                '[ ] task @u1 #prio #id:A #owner:"john doe"',
                "[x] done @u2 #done:2026-01-01",
                '[ ] literal "unclosed here',
            ]
        )
        self.assertEqual(match_document_lines(doc_q, compile_dsl('person:"u1"', CFG)), [0])
        self.assertEqual(match_document_lines(doc_q, compile_dsl('person:"@u1"', CFG)), [0])
        self.assertEqual(match_document_lines(doc_q, compile_dsl('tag:"prio"', CFG)), [0])
        self.assertEqual(match_document_lines(doc_q, compile_dsl('tag:"id:A"', CFG)), [0])
        self.assertEqual(
            match_document_lines(doc_q, compile_dsl('tag:"owner:john doe"', CFG)), [0]
        )
        self.assertEqual(
            match_document_lines(doc_q, compile_dsl('has-any-person:"u1,u9"', CFG)), [0]
        )
        self.assertEqual(
            match_document_lines(doc_q, compile_dsl('text:"unclosed', CFG)), [2]
        )
        self.assertEqual(
            match_document_lines(doc_q, compile_dsl(r'regexp:"^\\[ \\] task"', CFG)), [0]
        )
        with self.assertRaises(DslSyntaxError):
            compile_dsl(r'regexp:"^\[ \] task"', CFG)

        # 要望 8: validate_count_by & count_by_group
        self.assertEqual(validate_count_by("state"), ("state", None))
        self.assertEqual(validate_count_by("person"), ("person", None))
        self.assertEqual(validate_count_by("tag:Prio"), ("tag", "prio"))
        self.assertEqual(validate_count_by("tag:#prio"), ("tag", "prio"))
        for bad_cb in ("unknown", "tag:", "tag:#", "tag:bad!name"):
            with self.assertRaises(CliUsageError, msg=bad_cb):
                validate_count_by(bad_cb)

        doc_cb = parse_document(
            [
                "[ ] t1 @Alice #prio:high #flag",
                "[@] t2 @alice @Bob #prio:low",
                "[x] t3 @Bob #prio:high #done:2026-01-01",
                "/// note @Bob #prio",
            ]
        )
        all_idx = [0, 1, 2, 3]
        self.assertEqual(
            count_by_group([doc_cb], [all_idx], "state"),
            [("open", 1), ("progress", 1), ("done", 1)],
        )
        self.assertEqual(
            count_by_group([doc_cb], [all_idx], "person"),
            [("Bob", 3), ("Alice", 2)],
        )
        self.assertEqual(
            count_by_group([doc_cb], [all_idx], "tag:prio"),
            [("high", 2), ("(none)", 1), ("low", 1)],
        )


if __name__ == "__main__":
    unittest.main()
