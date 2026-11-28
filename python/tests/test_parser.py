"""altodo_lib.parser の単体テスト。"""

from __future__ import annotations

import os
import sys
import time
import unittest
from datetime import date
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from altodo import (
    LINT_CODES,
    CliUsageError,
    FileOperationError,
    LineKind,
    LintRules,
    TaskState,
    _find_scc_map,
    decode_altodo_bytes,
    extract_dates,
    extract_done_tag_value,
    extract_persons,
    extract_tags,
    is_strict_int,
    lint_document,
    lint_documents,
    mask_inline_code,
    parse_date_with_format,
    parse_document,
    parse_flags,
    resolve_done_date,
    split_altodo_text,
    validate_date_format,
    validate_lint_ignore_codes,
    validate_lint_rules,
)


class TestEncodingAndNewlines(unittest.TestCase):
    """文字コード・改行コード・NUL 検証のテスト。"""

    def test_empty_bytes(self) -> None:
        lines, nl, trailing = decode_altodo_bytes(b"", "empty.altodo")
        self.assertEqual(lines, [])
        self.assertEqual(nl, "\n")
        self.assertFalse(trailing)

    def test_lf_and_crlf_and_no_trailing_newline(self) -> None:
        lines, nl, trailing = decode_altodo_bytes(b"[ ] a\n[x] b\n", "a.altodo")
        self.assertEqual(lines, ["[ ] a", "[x] b"])
        self.assertEqual(nl, "\n")
        self.assertTrue(trailing)

        lines2, nl2, trailing2 = decode_altodo_bytes(
            b"[ ] a\r\n[x] b", "b.altodo"
        )
        self.assertEqual(lines2, ["[ ] a", "[x] b"])
        self.assertEqual(nl2, "\r\n")
        self.assertFalse(trailing2)

        # 先頭が LF 空行かつ末尾に CR がある場合でも LF と判定する（nl_pos == 0 境界）
        lines3, nl3, trailing3 = split_altodo_text("\n[ ] a\r", "c.altodo")
        self.assertEqual(lines3, ["", "[ ] a"])
        self.assertEqual(nl3, "\n")
        self.assertFalse(trailing3)

        # #3: UTF-8 BOM を自動除去して先頭見出し・タスクを解析できること
        bom_lines, bom_nl, bom_tr = decode_altodo_bytes(
            b"\xef\xbb\xbf# Head\n[x] a #done:2026-01-01\n", "bom.altodo"
        )
        self.assertEqual(bom_lines, ["# Head", "[x] a #done:2026-01-01"])
        self.assertEqual(bom_nl, "\n")
        self.assertTrue(bom_tr)
        doc_bom = parse_document(bom_lines)
        self.assertEqual(len(doc_bom.headings), 1)
        self.assertEqual(doc_bom.headings[0].text, "Head")

    def test_invalid_utf8_rejected(self) -> None:
        with self.assertRaises(FileOperationError):
            decode_altodo_bytes(b"\xff\xfe[ ] bad", "bad.altodo")

    def test_nul_byte_rejected(self) -> None:
        with self.assertRaises(FileOperationError):
            decode_altodo_bytes(b"[ ] bad\x00line\n", "nul.altodo")
        with self.assertRaises(FileOperationError):
            split_altodo_text("[ ] bad\x00line\n", "nul")

    def test_is_strict_int_excludes_bool(self) -> None:
        self.assertTrue(is_strict_int(0))
        self.assertTrue(is_strict_int(42))
        self.assertFalse(is_strict_int(True))
        self.assertFalse(is_strict_int(False))
        self.assertFalse(is_strict_int("1"))


class TestDateFormatAndInlineHelpers(unittest.TestCase):
    """日付書式・インラインコード・フラグ・タグ・担当者・日付・#done のテスト。"""

    def test_validate_date_format(self) -> None:
        validate_date_format("%Y-%m-%d")
        validate_date_format("%Y/%m/%d")
        validate_date_format("%d.%m.%Y")
        validate_date_format("%%%Y-%m-%d")
        for bad in (
            "",
            "%Y-%m",
            "%Y-%Y-%m-%d",
            "%Y-%m-%d-%d",
            "%Y-%m-%d %H",
            "%Y-%b-%d",
            "%Y-%m-%d%",
            123,
        ):
            with self.assertRaises(CliUsageError):
                validate_date_format(bad)  # type: ignore[arg-type]

    def test_parse_date_with_format(self) -> None:
        self.assertEqual(parse_date_with_format("2024-02-29"), date(2024, 2, 29))
        self.assertIsNone(parse_date_with_format("2025-02-29"))
        self.assertIsNone(parse_date_with_format("2026-02-30"))
        self.assertEqual(
            parse_date_with_format("31/01/2026", "%d/%m/%Y"),
            date(2026, 1, 31),
        )
        self.assertIsNone(parse_date_with_format("2026-01-01", "%Y/%m/%d"))

    def test_mask_inline_code(self) -> None:
        self.assertEqual(mask_inline_code("no ticks"), "no ticks")
        self.assertEqual(
            mask_inline_code("[ ] `#work` #real"),
            "[ ]         #real",
        )
        # 複数バッククォートと内部の単一バッククォート
        self.assertEqual(
            mask_inline_code("[ ] ``a ` #work` b`` #real"),
            "[ ]                  #real",
        )
        # 未閉バッククォートはマスクしない
        self.assertEqual(
            mask_inline_code("[ ] `unclosed #work"),
            "[ ] `unclosed #work",
        )
        # 長さ不一致のバッククォートは閉じない
        self.assertEqual(
            mask_inline_code("[ ] ``a #work ` b"),
            "[ ] ``a #work ` b",
        )
        # 末尾の単独バッククォートおよび末尾でちょうど閉じるインラインコード
        self.assertEqual(mask_inline_code("[ ] a`"), "[ ] a`")
        self.assertEqual(mask_inline_code("[ ] `#work`"), "[ ]        ")
        # #20: バックスラッシュエスケープされた開始バッククォートは開始しない（先頭 index 0 および 2 箇所含む）
        self.assertEqual(mask_inline_code(r"\`#real`"), r"\`#real`")
        self.assertEqual(mask_inline_code(r"[ ] \`a \`b"), r"[ ] \`a \`b")
        self.assertEqual(mask_inline_code(r"[ ] \`#real`"), r"[ ] \`#real`")
        self.assertEqual(mask_inline_code(r"[ ] \\`#code`"), "[ ] \\\\       ")
        # コードスパン内部の \ はリテラル扱い
        self.assertEqual(mask_inline_code(r"[ ] `a\` #real"), "[ ]      #real")
        # エスケープ直後に複数バッククォートがある場合は 2 文字目からコードスパン開始
        self.assertEqual(mask_inline_code(r"[ ] \``#code`"), r"[ ] \`       ")
        # #8: 長さの異なる未閉バッククォート列が並ぶ巨大行でも O(L) で高速に完了する
        huge = " ".join("`" * (k % 50 + 1) + "x" for k in range(4000)) + " #tag"
        t0 = time.perf_counter()
        masked_huge = mask_inline_code(huge)
        self.assertLess(time.perf_counter() - t0, 0.5)
        self.assertTrue(masked_huge.endswith(" #tag"))

    def test_parse_flags(self) -> None:
        self.assertEqual(parse_flags("task"), (False, 0))
        self.assertEqual(parse_flags("+ task"), (True, 0))
        self.assertEqual(parse_flags("! task"), (False, 1))
        self.assertEqual(parse_flags("!! task"), (False, 2))
        self.assertEqual(parse_flags("!!! task"), (False, 3))
        self.assertEqual(parse_flags("!!!! task"), (False, 3))
        self.assertEqual(parse_flags("+ !! task"), (True, 2))
        self.assertEqual(parse_flags("!!! + task"), (True, 3))
        # スペースなし・2 回目は無視
        self.assertEqual(parse_flags("+task"), (False, 0))
        self.assertEqual(parse_flags("!task"), (False, 0))
        self.assertEqual(parse_flags("+ + task"), (True, 0))
        self.assertEqual(parse_flags("! !! task"), (False, 1))

    def test_extract_tags_strict(self) -> None:
        self.assertEqual(
            extract_tags('[ ] a #work #k:v #q:"a b" #empty:"" #A_1-b'),
            [
                ("work", None),
                ("k", "v"),
                ("q", "a b"),
                ("empty", ""),
                ("A_1-b", None),
            ],
        )
        # Q3: 末尾境界厳密化・インラインコード除外
        self.assertEqual(
            extract_tags(
                '[ ] #work, (#paren) x#mid #k:"a b"xyz #k:"unclosed `#code` #ok'
            ),
            [("ok", None)],
        )
        self.assertEqual(
            extract_done_tag_value(
                [("work", None), ("DONE", "2026-10-01"), ("done", "2026-10-02")]
            ),
            "2026-10-01",
        )
        self.assertIsNone(extract_done_tag_value([("done", None)]))
        self.assertIsNone(
            extract_done_tag_value([("other", "2026-10-01"), ("done", None)])
        )

    def test_extract_persons_strict(self) -> None:
        self.assertEqual(
            extract_persons("@alice @田中 `@code` https://ex.com/a@b @[x] @]y"),
            ["alice", "田中"],
        )

    def test_extract_dates_strict(self) -> None:
        self.assertEqual(
            extract_dates("[ ] 2026-01-05 -> 2026-01-20 #work"),
            (date(2026, 1, 5), date(2026, 1, 20)),
        )
        self.assertEqual(
            extract_dates("[ ] -> 2026-02-28"),
            (None, date(2026, 2, 28)),
        )
        self.assertEqual(
            extract_dates("[ ] 2026-02-01 ->"),
            (date(2026, 2, 1), None),
        )
        # スペース不足・無効日付・インラインコード内は除外
        self.assertEqual(
            extract_dates("[ ] a->2026-01-01 2026-01-01x -> `-> 2026-03-01` -> 2026-02-30"),
            (None, None),
        )
        # カスタム日付書式およびタブ区切り（#20）
        self.assertEqual(
            extract_dates("[ ] 2026/05/01 -> 2026/05/10", "%Y/%m/%d"),
            (date(2026, 5, 1), date(2026, 5, 10)),
        )
        self.assertEqual(
            extract_dates("[ ]\t2026-05-01 ->\t#tag"),
            (date(2026, 5, 1), None),
        )
        self.assertEqual(
            extract_dates("[ ]\t-> 2026-05-10\t#tag"),
            (None, date(2026, 5, 10)),
        )

    def test_resolve_done_date_with_timezone_and_overflow(self) -> None:
        old_tz = os.environ.get("TZ")
        os.environ["TZ"] = "Asia/Tokyo"
        if hasattr(time, "tzset"):
            time.tzset()
        try:
            # 2026-10-02T20:00:00Z は JST では 2026-10-03 05:00:00
            self.assertEqual(
                resolve_done_date("2026-10-02T20:00:00Z"), date(2026, 10, 3)
            )
            self.assertEqual(
                resolve_done_date("2026-10-02T20:00:00+0000"), date(2026, 10, 3)
            )
            self.assertEqual(
                resolve_done_date("2026-10-03T01:00:00+09:00"), date(2026, 10, 3)
            )
            # #18: ±HH のみのオフセット、#19: 任意桁数の小数秒（Python 3.10 互換）
            self.assertEqual(
                resolve_done_date("2026-10-02T20:00+00"), date(2026, 10, 3)
            )
            self.assertEqual(
                resolve_done_date("2026-10-03T01:00+09"), date(2026, 10, 3)
            )
            self.assertEqual(
                resolve_done_date("2026-10-02T20:00:00.123456789Z"),
                date(2026, 10, 3),
            )
            self.assertEqual(
                resolve_done_date("2026-10-02T20:00:00.5Z"),
                date(2026, 10, 3),
            )
            # オフセットなしは記載暦日そのまま
            self.assertEqual(
                resolve_done_date("2026-10-02T23:59:59"), date(2026, 10, 2)
            )
            self.assertEqual(resolve_done_date("2026-10-02"), date(2026, 10, 2))
            self.assertIsNone(resolve_done_date("2026-10-02T25:00:00"))
            self.assertIsNone(resolve_done_date("2026-02-30"))
            # Unix 秒 (1790971200 = 2026-10-02T20:00:00Z → JST 2026-10-03)
            self.assertEqual(
                resolve_done_date("1790971200"), date(2026, 10, 3)
            )
            # 範囲外巨大 Unix 秒は例外にせず None
            self.assertIsNone(resolve_done_date("99999999999999999999"))
            # 8 桁以下は Unix 秒とみなさない
            self.assertIsNone(resolve_done_date("12345678"))
            # date_format フォールバック
            self.assertEqual(
                resolve_done_date("03/10/2026", "%d/%m/%Y"), date(2026, 10, 3)
            )
            self.assertIsNone(resolve_done_date(""))
        finally:
            if old_tz is None:
                os.environ.pop("TZ", None)
            else:
                os.environ["TZ"] = old_tz
            if hasattr(time, "tzset"):
                time.tzset()


class TestParseDocument(unittest.TestCase):
    """文書全体の 1 パス解析（Q1〜Q6）のテスト。"""

    def test_q1_strict_task_and_comment_lines(self) -> None:
        lines = [
            "[ ] open",
            "[@] progress",
            "[w] waiting",
            "[x] done",
            "[~] cancelled",
            "[x]",  # 行末直後 OK
            "[] empty brackets",
            "[X] uppercase",
            "[W] uppercase",
            "[ ]nospace",
            "[x](https://example.com)",
            "\t[ ] tab indent",
            "/// valid comment",
            "///",
            "///nospace",
            "\t/// tab comment",
        ]
        doc = parse_document(lines)
        self.assertEqual(doc.lines[0].kind, LineKind.TASK)
        self.assertEqual(doc.lines[0].state, TaskState.OPEN)
        self.assertEqual(doc.lines[1].state, TaskState.PROGRESS)
        self.assertEqual(doc.lines[2].state, TaskState.WAITING)
        self.assertEqual(doc.lines[3].state, TaskState.DONE)
        self.assertEqual(doc.lines[4].state, TaskState.CANCELLED)
        self.assertEqual(doc.lines[5].kind, LineKind.TASK)
        self.assertEqual(doc.lines[5].body, "")
        for idx in (6, 7, 8, 9, 10, 11, 13, 14, 15):
            self.assertEqual(
                doc.lines[idx].kind, LineKind.OTHER, f"line {idx} should be OTHER"
            )
        self.assertEqual(doc.lines[12].kind, LineKind.COMMENT)
        self.assertEqual(doc.lines[12].body, "valid comment")

    def test_q2_multiline_comments_and_comment_code_fence(self) -> None:
        lines = [
            "[ ] parent",
            "    comment line 1",
            "    ",  # M スペースのみ行は継続
            "    ```python",
            "        def f():",
            "",  # 0 文字空行もフェンス内なので継続
            "    [ ] not a task inside fence",
            "    ```",
            "    comment line after fence",
            "    /// child single comment",
            "        nested mlc",
            "  two spaces ends mlc",
        ]
        doc = parse_document(lines)
        self.assertEqual(doc.lines[0].multiline_comment_range, (1, 8))
        for idx in range(1, 9):
            self.assertEqual(doc.lines[idx].kind, LineKind.MULTILINE_COMMENT)
        self.assertTrue(doc.lines[3].in_comment_fence)
        self.assertTrue(doc.lines[5].in_comment_fence)
        self.assertTrue(doc.lines[6].in_comment_fence)
        self.assertTrue(doc.lines[7].in_comment_fence)
        self.assertFalse(doc.lines[8].in_comment_fence)
        self.assertEqual(doc.lines[9].kind, LineKind.COMMENT)
        self.assertEqual(doc.lines[9].multiline_comment_range, (10, 10))
        self.assertEqual(doc.lines[10].kind, LineKind.MULTILINE_COMMENT)
        self.assertEqual(doc.lines[11].kind, LineKind.OTHER)

    def test_top_level_fenced_code_block_and_info_string_rule(self) -> None:
        lines = [
            "   ```bash",  # 3 スペース開始フェンス（有効）
            "# Not a heading",
            "    ```",  # 4 スペースはトップレベル終了フェンスにならない
            "[ ] still inside fence",
            "   ```",  # 3 スペース終了フェンス（有効）
            "    ```",  # 4 スペースはトップレベル開始フェンスにならない
            "```foo`bar",  # info string に ` を含むため開始フェンスではない
            "[ ] real task",
            "~~~",
            "[ ] unclosed fence to EOF",
        ]
        doc = parse_document(lines)
        for idx in range(0, 5):
            self.assertEqual(doc.lines[idx].kind, LineKind.CODE_BLOCK)
        self.assertEqual(doc.lines[5].kind, LineKind.OTHER)
        self.assertEqual(doc.lines[6].kind, LineKind.OTHER)
        self.assertEqual(doc.lines[7].kind, LineKind.TASK)
        self.assertEqual(doc.lines[8].kind, LineKind.CODE_BLOCK)
        self.assertEqual(doc.lines[9].kind, LineKind.CODE_BLOCK)
        self.assertEqual(doc.headings, [])

    def test_headings_setext_paths_and_ancestors(self) -> None:
        lines = [
            "Project A",
            "=========",
            "[ ] root task -> 2026-01-01",
            "    [ ] child task",
            "    /// child comment",
            "        comment mlc",
            "## Sub Section ##",
            "    [ ] indented after heading has no parent",
            "Sub Setext",
            "----------",
            "[ ] under sub setext",
        ]
        doc = parse_document(lines)
        self.assertEqual(len(doc.headings), 3)
        self.assertEqual(doc.headings[0].level, 1)
        self.assertEqual(doc.headings[0].text, "Project A")
        self.assertTrue(doc.headings[0].is_setext)
        self.assertEqual(doc.headings[0].underline_idx, 1)
        self.assertEqual(doc.headings[0].section_end, 10)
        self.assertEqual(doc.headings[0].direct_end, 5)

        self.assertEqual(doc.headings[1].level, 2)
        self.assertEqual(doc.headings[1].text, "Sub Section")
        self.assertEqual(
            doc.headings[1].path, ((1, "Project A"), (2, "Sub Section"))
        )
        self.assertEqual(doc.headings[1].section_end, 7)

        self.assertEqual(doc.headings[2].level, 2)
        self.assertEqual(doc.headings[2].text, "Sub Setext")
        self.assertEqual(
            doc.heading_path_for_line(10), ((1, "Project A"), (2, "Sub Setext"))
        )

        # 親子タスク索引と見出しリセット
        self.assertIsNone(doc.lines[2].parent_task_idx)
        self.assertIsNone(doc.lines[2].root_task_idx)
        self.assertEqual(doc.lines[3].parent_task_idx, 2)
        self.assertEqual(doc.lines[3].root_task_idx, 2)
        self.assertEqual(doc.lines[4].parent_task_idx, 2)
        self.assertEqual(doc.lines[4].root_task_idx, 2)
        # line 5 (indent 8) の直近のインデント浅タスクは line 3 (indent 4)
        self.assertEqual(doc.lines[5].parent_task_idx, 3)
        self.assertEqual(doc.lines[5].root_task_idx, 2)
        # 見出しでリセットされる
        self.assertIsNone(doc.lines[7].parent_task_idx)
        self.assertIsNone(doc.lines[7].root_task_idx)

        # Q4: 見出し行のインライン要素はフィルタ対象外
        doc_h = parse_document(["# Heading #tag @alice -> 2026-01-01"])
        self.assertEqual(doc_h.line_tags(0), [])
        self.assertEqual(doc_h.line_persons(0), [])
        self.assertEqual(doc_h.line_dates(0), (None, None))

        # 兄弟タスク・インデント 0 後続タスク・インデント 0 /// 行の親子・ルート境界
        doc_sib = parse_document(
            [
                "[ ] root 1",
                "    [ ] child 1",
                "    [ ] child 2",
                "[ ] root 2",
                "/// top comment",
            ]
        )
        self.assertEqual(doc_sib.lines[2].parent_task_idx, 0)
        self.assertIsNone(doc_sib.lines[3].parent_task_idx)
        self.assertIsNone(doc_sib.lines[3].root_task_idx)
        self.assertIsNone(doc_sib.lines[4].parent_task_idx)
        self.assertIsNone(doc_sib.lines[4].root_task_idx)

    def test_unclosed_comment_fence_yaml_front_matter_and_indented_atx(self) -> None:
        # #1: 未閉じコメント内フェンスは通常テキスト扱いとし、後続の見出し・未完了タスクを保護
        lines_f1 = [
            "# Top",
            "[x] done task #done:2026-01-01",
            "    ```python",  # info string あり: 閉じフェンス候補が空になる境界も検証
            "    code never closed",
            "",
            "# Important",
            "[ ] open task",
        ]
        doc_f1 = parse_document(lines_f1)
        self.assertEqual(doc_f1.unclosed_comment_fences, (2,))
        self.assertEqual(doc_f1.lines[2].kind, LineKind.MULTILINE_COMMENT)
        self.assertFalse(doc_f1.lines[2].in_comment_fence)
        self.assertEqual(doc_f1.lines[5].kind, LineKind.HEADING)
        self.assertEqual(doc_f1.lines[6].kind, LineKind.TASK)

        # 非閉じ行（info string あり・長さ不足・文字違い）は閉じフェンスにしない
        lines_f2 = [
            "[x] done 2",
            "    ````",
            "    ````notclose",  # info string ありは閉じフェンスにしない
            "    ```",  # 長さ不足は閉じフェンスにしない
            "    ~~~~",  # 文字違いは閉じフェンスにしない
            "",
            "[ ] open 2",
        ]
        doc_f2 = parse_document(lines_f2)
        self.assertEqual(doc_f2.unclosed_comment_fences, (1, 2, 3, 4))
        self.assertEqual(doc_f2.lines[6].kind, LineKind.TASK)

        # #9: YAML front matter が偽の Setext 見出しにならず、0〜3 字下げ ATX 見出しを認識
        lines_fm = [
            "---",
            "title: my doc",
            "---",
            "  ## Indented Heading",
            "[ ] task",
        ]
        doc_fm = parse_document(lines_fm)
        self.assertEqual(doc_fm.front_matter_lines, 3)
        self.assertEqual(len(doc_fm.headings), 1)
        self.assertEqual(doc_fm.headings[0].level, 2)
        self.assertEqual(doc_fm.headings[0].text, "Indented Heading")
        self.assertEqual(doc_fm.lines[1].kind, LineKind.OTHER)
        # 2 行最小 front matter（--- / ---）および 1 行のみの ---（閉じなし）
        self.assertEqual(parse_document(["---", "---"]).front_matter_lines, 2)
        self.assertEqual(parse_document(["---"]).front_matter_lines, 0)
        self.assertEqual(parse_document([]).front_matter_lines, 0)

    def test_lint_document_all_checks(self) -> None:
        lines = [
            "---",
            "[X] ignored in front matter",
            "---",
            "[X] upper",  # 4: front matter 直後（line_idx == front_matter_lines）境界検証
            "[x] missing done #id:d1",  # 5
            "[x] bad done #done:not-a-date",  # 6
            "[~] cancelled no done",  # 7 (N7: cancelled-missing-timestamp)
            "[~] cancelled bad done #done:bad",  # 8 (N7: 不正 #done 日付も検出)
            "[ ] open with done #done:2026-01-01 #id:d1 #dep:missing",  # 9
            "  [ ] bad indent",  # 10
            "\t[ ] tab task",  # 11
            "[ ]nospace",  # 12
            "[x] with comment fence #done:2026-01-01",  # 13
            "    ```",  # 14
            "    unclosed comment fence",  # 15
            "",  # 16
            "[ ] empty id #id: and empty quote #id:\"\" and `#id:`",  # 17
            "[ ] empty seq #seq-tasks",  # 18
            "    /// comment child does not satisfy seq-tasks",  # 19
            "[ ] bad dates 2026-02-30 -> 2026-02-31 #group-due:2026-13-45 #group-start:2026-02-30",  # 20
            "[x] dup done #done:2026-11-28T10:00:00+09:00 #done:2026-11-01",  # 21
            "[ ] cyc1 #id:c1 #dep:c2",  # 22
            "[ ] cyc2 #id:c2 #dep:c1",  # 23
            "[ ] self cyc #id:s1 #dep:s1",  # 24
            "[ ] branch to cyc #id:br1 #dep:c1",  # 25 (循環外の枝: circular-dep にしない)
            "```",  # 26
            "unclosed top fence",  # 27
        ]
        doc = parse_document(lines)
        issues = lint_document(doc)
        codes = {issue.code for issue in issues}
        default_codes = LINT_CODES - {
            "max-depth-exceeded",
            "line-too-long",
            "too-many-roots-per-heading",
            "missing-id",
            "invalid-id-format",
        }
        self.assertEqual(codes, default_codes)
        # front matter 内の [X] は検出しない、直後行 (4 行目) の [X] および不正 #done 日付行 (6, 8 行目) は検出する
        self.assertTrue(all(issue.line_no > 3 for issue in issues))
        done_missing_lines = {
            issue.line_no
            for issue in issues
            if issue.code == "done-missing-timestamp"
        }
        self.assertEqual(done_missing_lines, {5, 6})
        cancelled_missing_lines = {
            issue.line_no
            for issue in issues
            if issue.code == "cancelled-missing-timestamp"
        }
        self.assertEqual(cancelled_missing_lines, {7, 8})
        invalid_syntax_lines = {
            issue.line_no
            for issue in issues
            if issue.code == "invalid-task-syntax"
        }
        self.assertEqual(invalid_syntax_lines, {4, 11, 12})
        circular_lines = {
            issue.line_no
            for issue in issues
            if issue.code == "circular-dep"
        }
        self.assertEqual(circular_lines, {22, 23, 24})
        # 行 20 に 4 件（開始日・期日・#group-due・#group-start）の invalid-date
        invalid_date_issues = [i for i in issues if i.code == "invalid-date"]
        self.assertEqual(len(invalid_date_issues), 4)
        self.assertTrue(all(i.line_no == 20 for i in invalid_date_issues))

        clean_doc = parse_document(
            [
                "[ ] ok #id:t1 #seq-tasks #group-start:2026-01-01 #group-due:2026-01-31 2026-01-01 -> 2026-01-31",
                "    [x] done child #done:2026-01-01 #dep:t1",
                "    [~] cancelled child #done:2026-01-01",
                "[ ] plain tag #work and valued #seq-tasks:v1",
                "/// comment with `#id:` in inline code and #dep:t1",
            ]
        )
        self.assertEqual(lint_document(clean_doc), [])

    def test_lint_documents_cross_file_ref_ignore_and_graph(self) -> None:
        # validate_lint_ignore_codes の正規化とエラー検証
        self.assertEqual(
            validate_lint_ignore_codes(["dangling-dep", " empty-seq-tasks , invalid-date "]),
            frozenset({"dangling-dep", "empty-seq-tasks", "invalid-date"}),
        )
        with self.assertRaises(CliUsageError):
            validate_lint_ignore_codes(["unknown-code"])
        with self.assertRaises(CliUsageError):
            validate_lint_ignore_codes(["dangling-dep,"])

        # N6: _find_scc_map（反復版 Tarjan SCC）の正確性と O(V+E) 線形性能
        g = {
            "a": {"b"},
            "b": {"c", "d"},
            "c": {"a"},
            "d": {"e"},
            "x": {"a"},
            "s": {"s"},
        }
        scc = _find_scc_map(g)
        self.assertEqual(scc["a"], scc["b"])
        self.assertEqual(scc["b"], scc["c"])
        self.assertNotEqual(scc["a"], scc["d"])
        self.assertNotEqual(scc["d"], scc["e"])
        self.assertNotEqual(scc["x"], scc["a"])
        self.assertEqual(scc["s"], scc["s"])
        # 5000 件の鎖でも線形時間で瞬時に完了（旧 O(V^2) では 1 秒超）
        chain_n = 5000
        chain_g = {f"I{i}": {f"I{i + 1}"} for i in range(chain_n)}
        t0 = time.perf_counter()
        chain_scc = _find_scc_map(chain_g)
        self.assertLess(time.perf_counter() - t0, 0.5)
        self.assertNotEqual(chain_scc["I0"], chain_scc[f"I{chain_n}"])

        # N1: 複数ファイル共有 ID 名前空間（#dep 解決・ファイル間重複・ファイル間循環）
        doc_todo = parse_document(
            [
                "[ ] task1 #id:T1 #dep:D1",
                "[ ] task2 #id:DUP #dep:MISSING",
                "[ ] cross cyc #id:X1 #dep:X2",
            ]
        )
        doc_done = parse_document(
            [
                "[x] done1 #id:D1 #done:2026-01-01",
                "[x] done2 #id:DUP #done:2026-01-01",
                "[x] cross cyc2 #id:X2 #dep:X1 #done:2026-01-01",
            ]
        )
        cross = lint_documents([("todo.altodo", doc_todo), ("done.altodo", doc_done)])
        # D1 参照は解決され dangling-dep にならない。MISSING のみ dangling-dep
        dangling = [(lbl, i.line_no) for lbl, i in cross if i.code == "dangling-dep"]
        self.assertEqual(dangling, [("todo.altodo", 2)])
        # ファイル間 duplicate-id は後出ファイル側で検出され先行ファイル名を含む
        dups = [(lbl, i.line_no, i.message) for lbl, i in cross if i.code == "duplicate-id"]
        self.assertEqual(len(dups), 1)
        self.assertEqual((dups[0][0], dups[0][1]), ("done.altodo", 2))
        self.assertIn("todo.altodo:2", dups[0][2])
        # ファイル間 circular-dep
        cycs = {(lbl, i.line_no) for lbl, i in cross if i.code == "circular-dep"}
        self.assertEqual(cycs, {("todo.altodo", 3), ("done.altodo", 3)})

        # --ref 相当: ref_docs 自身の警告（missing #done・内部重複等）は報告せず、参照解決と衝突検出のみ行う
        doc_ref_noisy = parse_document(
            [
                "[x] ref ok #id:D1",  # done-missing-timestamp があるが ref なので報告されない
                "[x] ref dup #id:D1",  # ref 内重複も報告されない
                "[x] ref collide #id:DUP #done:2026-01-01",
                "[x] ref cyc #id:X2 #dep:X1 #done:2026-01-01",
            ]
        )
        with_ref = lint_documents(
            [("todo.altodo", doc_todo)],
            ref_docs=[("done.altodo", doc_ref_noisy)],
        )
        self.assertTrue(all(lbl == "todo.altodo" for lbl, _ in with_ref))
        ref_codes = [(i.line_no, i.code) for _, i in with_ref]
        self.assertEqual(
            ref_codes,
            [
                (2, "dangling-dep"),
                (2, "duplicate-id"),
                (3, "circular-dep"),
            ],
        )

        # ignore_codes 指定で該当コードを除外
        filtered = lint_documents(
            [("todo.altodo", doc_todo)],
            ref_docs=[("done.altodo", doc_ref_noisy)],
            ignore_codes={"dangling-dep", "duplicate-id"},
        )
        self.assertEqual([(i.line_no, i.code) for _, i in filtered], [(3, "circular-dep")])

    def test_lint_project_rules_and_validation(self) -> None:
        # validate_lint_rules の境界と不正値検証
        self.assertIsNone(validate_lint_rules(LintRules(max_depth=0, max_line_length=1, max_roots_per_heading=1, require_id="roots")))
        self.assertIsNotNone(validate_lint_rules(LintRules(require_id="all", id_pattern=r"T\d{8}-\d+")))
        for bad_rules in (
            LintRules(max_depth=-1),
            LintRules(max_depth=True),  # type: ignore[arg-type]
            LintRules(max_line_length=0),
            LintRules(max_line_length=False),  # type: ignore[arg-type]
            LintRules(max_roots_per_heading=0),
            LintRules(max_roots_per_heading=True),  # type: ignore[arg-type]
            LintRules(require_id="invalid"),
            LintRules(id_pattern=""),
            LintRules(id_pattern="[unclosed"),
        ):
            with self.assertRaises(CliUsageError, msg=str(bad_rules)):
                validate_lint_rules(bad_rules)

        # 全 5 規約オプションの境界テスト（超過=検出、ちょうど上限=OK）
        doc = parse_document(
            [
                "[ ] headless 1 #id:T20261128-1",  # 1
                "[ ] headless 2 #id:BAD",  # 2: headless 2件目超過 + id_pattern 不一致
                "# Section",  # 3
                "[ ] root 1 #id:T20261128-2",  # 4 (len=26)
                "    [ ] depth 1",  # 5: depth=1 == max_depth(1) -> OK; require_id=roots -> OK
                "        [ ] depth 2 too deep",  # 6: depth=2 > 1 -> max-depth-exceeded
                "[ ] root 2 missing id and very long line exceeding thirty chars",  # 7: missing-id + line-too-long + heading root 2件目超過
                "# Exact Limit Section",  # 8: 配下ルートちょうど 1 件（== limit）-> OK
                "[ ] exact 35 chars! #id:T20261128-9",  # 9: len == 35 (== max_line_length) -> OK
            ]
        )
        self.assertEqual(len(doc.lines[8].raw), 35)
        rules_roots = LintRules(
            max_depth=1,
            max_line_length=35,
            max_roots_per_heading=1,
            require_id="roots",
            id_pattern=r"T\d{8}-\d+",
        )
        issues = lint_document(doc, rules=rules_roots)
        by_code = {(i.line_no, i.code) for i in issues}
        self.assertEqual(
            by_code,
            {
                (2, "invalid-id-format"),
                (2, "too-many-roots-per-heading"),
                (3, "too-many-roots-per-heading"),
                (6, "max-depth-exceeded"),
                (7, "line-too-long"),
                (7, "missing-id"),
            },
        )
        # require_id="all" では子タスク (5, 6 行目) にも missing-id が報告される
        all_id_issues = lint_document(doc, rules=LintRules(require_id="all"))
        self.assertEqual(
            {i.line_no for i in all_id_issues if i.code == "missing-id"},
            {5, 6, 7},
        )
        # M1: 空の #id: 行では empty-id のみを報告し、missing-id を重複報告しない
        empty_id_doc = parse_document(["[ ] blank id #id:"])
        empty_id_codes = [
            i.code
            for i in lint_document(empty_id_doc, rules=LintRules(require_id="roots"))
        ]
        self.assertEqual(empty_id_codes, ["empty-id"])


if __name__ == "__main__":
    unittest.main()
