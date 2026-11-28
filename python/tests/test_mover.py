"""altodo_lib.mover の単体・結合テスト。"""

from __future__ import annotations

import os
import stat
import sys
import tempfile
import time
import unittest
from datetime import date
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from altodo import (
    CliUsageError,
    ExitCode,
    FileOperationError,
    MovePreconditionError,
    MoveUnit,
    PartialMoveError,
    _build_updated_done_lines_with_dedup,
    _dedup_trailing_entries,
    _extract_movable_with_stats,
    _trim_trailing_blank_pos,
    build_updated_done_lines,
    build_updated_source_lines,
    execute_move_done,
    extract_movable_entries,
    parse_document,
    plan_move_done,
    resolve_default_done_path,
    validate_after_days,
    validate_done_suffix,
    validate_move_preconditions,
)


class TestMoverPureLogic(unittest.TestCase):
    """mover の純粋ロジック（抽出・階層見出し挿入・インデント調整）のテスト。"""

    def test_validate_suffix_and_after_days(self) -> None:
        self.assertEqual(validate_done_suffix("_done"), "_done")
        for bad in ("", "a/b", "a\\b", "..", "_done\x00"):
            with self.assertRaises(CliUsageError, msg=bad):
                validate_done_suffix(bad)

        self.assertIsNone(validate_after_days(None))
        self.assertEqual(validate_after_days(0), 0)
        self.assertEqual(validate_after_days(7), 7)
        for bad_days in (-1, True, False, "7"):
            with self.assertRaises(CliUsageError, msg=str(bad_days)):
                validate_after_days(bad_days)  # type: ignore[arg-type]

        self.assertEqual(
            resolve_default_done_path("notes/todo.altodo"),
            "notes/todo_done.altodo",
        )
        self.assertEqual(resolve_default_done_path("todo"), "todo_done")
        self.assertEqual(
            resolve_default_done_path("todo.altodo", "_archive"),
            "todo_archive.altodo",
        )

    def test_extract_subtree_and_line_modes(self) -> None:
        lines = [
            "# Project A",
            "[x] done root",
            "    [x] done child",
            "",
            "    [~] cancelled child after blank",
            "        comment line",
            "        ```python",
            "",
            "            code inside comment fence",
            "        ```",
            "[x] mixed root",
            "    [ ] still open child",
            "[ ] open root",
            "    [x] done child under open root",
            "        child mlc",
            "[~] cancelled standalone",
        ]
        doc = parse_document(lines)

        # subtree: done root (1..9) と cancelled standalone (15) のみ移動
        sub_entries = extract_movable_entries(doc, unit=MoveUnit.SUBTREE)
        self.assertEqual(len(sub_entries), 2)
        self.assertEqual((sub_entries[0].start_idx, sub_entries[0].end_idx), (1, 9))
        self.assertEqual(sub_entries[0].heading_path, ((1, "Project A"),))
        self.assertEqual((sub_entries[1].start_idx, sub_entries[1].end_idx), (15, 15))

        # line: すべての [x] / [~] タスク行（＋直後の複数行コメント）が個別に移動
        line_entries = extract_movable_entries(doc, unit=MoveUnit.LINE)
        self.assertEqual(
            [(e.start_idx, e.end_idx) for e in line_entries],
            [(1, 1), (2, 2), (4, 9), (10, 10), (13, 14), (15, 15)],
        )
        # インデント 4 の子タスクは 0 へ正規化され、複数行コメントも相対インデント保持
        self.assertEqual(
            line_entries[4].lines,
            ("[x] done child under open root", "    child mlc"),
        )

        # 元ファイル更新結果
        remaining = build_updated_source_lines(lines, sub_entries)
        self.assertIn("[x] mixed root", remaining)
        self.assertIn("    [ ] still open child", remaining)
        self.assertNotIn("[x] done root", remaining)
        self.assertNotIn("[~] cancelled standalone", remaining)

    def test_after_days_with_timezone_and_subtree_check(self) -> None:
        old_tz = os.environ.get("TZ")
        os.environ["TZ"] = "Asia/Tokyo"
        if hasattr(time, "tzset"):
            time.tzset()
        try:
            # 基準日 2026-10-10、after_days=7 → 2026-10-03 以前が対象
            # 2026-10-02T20:00:00Z = JST 2026-10-03 (ちょうど 7 日前 → 対象)
            # 2026-10-03T16:00:00Z = JST 2026-10-04 (6 日前 → 対象外)
            lines = [
                "[x] exactly 7 days JST #done:2026-10-02T20:00:00Z",
                "[x] only 6 days JST #done:2026-10-03T16:00:00Z",
                "[x] no done tag",
                "[x] parent old #done:2026-10-01",
                "    [x] child missing done",
                "[x] parent old 2 #done:2026-10-01",
                "    [x] child old 2 #done:2026-10-02",
            ]
            doc = parse_document(lines)
            entries = extract_movable_entries(
                doc,
                unit=MoveUnit.SUBTREE,
                after_days=7,
                today=date(2026, 10, 10),
            )
            self.assertEqual(
                [(e.start_idx, e.end_idx) for e in entries],
                [(0, 0), (5, 6)],
            )
        finally:
            if old_tz is None:
                os.environ.pop("TZ", None)
            else:
                os.environ["TZ"] = old_tz
            if hasattr(time, "tzset"):
                time.tzset()

    def test_heading_hierarchy_insertion_cases(self) -> None:
        # 1) 親違い同名見出しの分離、途中一致、完全一致、コードブロック無視、Setext 正規化
        src_lines = [
            "Project A",
            "=========",
            "Tasks",
            "-----",
            "[x] from A tasks",
            "# Project B",
            "## Tasks",
            "[x] from B tasks",
            "## Brand New",
            "[x] from B new",
            "# Brand New Top",
            "[x] from top new 1",
            "[x] from top new 2",
        ]
        src_doc = parse_document(src_lines)
        entries = extract_movable_entries(src_doc)

        done_lines = [
            "```bash",
            "# Project A",
            "## Tasks",
            "```",
            "# Project A",
            "## Tasks",
            "[x] existing A",
            "",
            "# Project B",
            "[x] existing B root",
        ]
        updated = build_updated_done_lines(done_lines, entries)
        # Project A > Tasks は既存セクションへ
        idx_a = updated.index("[x] existing A")
        self.assertEqual(updated[idx_a + 1], "[x] from A tasks")
        # Project B 配下に ## Tasks と ## Brand New が作成される（Project A > Tasks に混ざらない）
        idx_b = updated.index("# Project B")
        idx_b_tasks = updated.index("## Tasks", idx_b)
        self.assertEqual(updated[idx_b_tasks + 1], "[x] from B tasks")
        idx_b_new = updated.index("## Brand New", idx_b)
        self.assertEqual(updated[idx_b_new + 1], "[x] from B new")
        # Brand New Top の 2 件は同一見出し下にまとまる
        idx_top = updated.index("# Brand New Top")
        self.assertEqual(updated[idx_top + 1], "[x] from top new 1")
        self.assertEqual(updated[idx_top + 2], "[x] from top new 2")

    def test_duplicate_heading_first_match_and_empty_path(self) -> None:
        src_doc = parse_document(["[x] headless", "# Dup", "[x] for dup"])
        entries = extract_movable_entries(src_doc)
        done_lines = [
            "# Dup",
            "[x] first",
            "",
            "# Dup",
            "[x] second",
        ]
        updated = build_updated_done_lines(done_lines, entries)
        # 重複見出しは最初に出現した # Dup へ挿入、#2: 見出しなしタスクは先頭（見出しなし領域）へ配置
        self.assertEqual(updated[0], "[x] headless")
        self.assertEqual(updated[1], "")
        self.assertEqual(updated[2], "# Dup")
        self.assertEqual(updated[3], "[x] first")
        self.assertEqual(updated[4], "[x] for dup")

    def test_insertion_blank_line_boundaries(self) -> None:
        # 1) 見出し直下が空行のみのセクションへ挿入（min_idx 境界、見出しの前へ食い込まない）
        self.assertEqual(_trim_trailing_blank_pos(["", "", ""], 3, 1), 1)
        src1 = parse_document(["# A", "[x] task A"])
        done1 = ["# A", "", "", "# B", "[x] task B"]
        res1 = build_updated_done_lines(done1, extract_movable_entries(src1))
        self.assertEqual(res1, ["# A", "[x] task A", "", "", "# B", "[x] task B"])

        # 2) 途中一致の空行制御（親セクション末尾が非空行 vs #15 見出し直後空行スタイル追従）
        src2 = parse_document(["# P", "## Sub", "[x] s1"])
        entries2 = extract_movable_entries(src2)
        res2_nonblank = build_updated_done_lines(["# P", "[x] p1"], entries2)
        self.assertEqual(res2_nonblank, ["# P", "[x] p1", "", "## Sub", "[x] s1"])
        res2_blank = build_updated_done_lines(["# P", "", "# Q"], entries2)
        self.assertEqual(res2_blank, ["# P", "", "## Sub", "", "[x] s1", "", "# Q"])

        # 3) 全不一致（新規トップ見出し）の空行制御（空 done・末尾空行・末尾非空行）
        src3 = parse_document(["# New", "[x] n1"])
        entries3 = extract_movable_entries(src3)
        self.assertEqual(
            build_updated_done_lines([], entries3),
            ["# New", "[x] n1"],
        )
        self.assertEqual(
            build_updated_done_lines(["# Old", "[x] o1"], entries3),
            ["# Old", "[x] o1", "", "# New", "[x] n1"],
        )
        self.assertEqual(
            build_updated_done_lines(["# Old", "[x] o1", ""], entries3),
            ["# Old", "[x] o1", "", "# New", "[x] n1"],
        )

    def test_feedback_bugs_1_2_13_14_and_15(self) -> None:
        # #1: 未閉じコメント内フェンスがあっても後続の見出し・未完了タスクは移動されない
        f1_lines = [
            "# Top",
            "[x] done task #done:2026-01-01",
            "    ```",
            "    code never closed",
            "",
            "# Important",
            "[ ] open task",
        ]
        f1_doc = parse_document(f1_lines)
        f1_entries = extract_movable_entries(f1_doc)
        self.assertEqual(len(f1_entries), 1)
        self.assertEqual((f1_entries[0].start_idx, f1_entries[0].end_idx), (1, 3))
        remaining = build_updated_source_lines(f1_lines, f1_entries)
        self.assertIn("# Important", remaining)
        self.assertIn("[ ] open task", remaining)

        # #2: 見出しなしタスク + 見出し付きタスクを新規 done へ移動すると見出しなしが先頭に来る
        h_doc = parse_document(
            ["[x] headless #done:2026-01-01", "", "# H1", "[x] in h1 #done:2026-01-01"]
        )
        h_done = build_updated_done_lines([], extract_movable_entries(h_doc))
        self.assertEqual(
            h_done,
            ["[x] headless #done:2026-01-01", "", "# H1", "[x] in h1 #done:2026-01-01"],
        )

        # #13: --include-cancelled-without-done で #done なしの [~] を移動対象に含められる
        c_doc = parse_document(["[~] dropped", "[x] no done"])
        self.assertEqual(
            extract_movable_entries(c_doc, after_days=1, today=date(2026, 10, 10)),
            [],
        )
        c_entries = extract_movable_entries(
            c_doc,
            after_days=1,
            today=date(2026, 10, 10),
            include_cancelled_without_done=True,
        )
        self.assertEqual(len(c_entries), 1)
        self.assertEqual(c_entries[0].lines, ("[~] dropped",))

        # #14: 削除箇所を跨ぐ連続空行の蓄積を 1 行に整える
        b_lines = ["# H", "", "[x] moved", "", "[ ] keep"]
        b_doc = parse_document(b_lines)
        b_rem = build_updated_source_lines(b_lines, extract_movable_entries(b_doc))
        self.assertEqual(b_rem, ["# H", "", "[ ] keep"])

        # SkipStats の内訳検証（subtree / line 双方、件数を非対称にして誤加算も検出）および見出し末尾 done 境界
        st_doc = parse_document(
            [
                "[x] no done 1",
                "[x] no done 2",
                "[x] too recent #done:2026-10-09",
                "[x] has open child #done:2026-10-01",
                "    [ ] open child",
            ]
        )
        _, stats_sub = _extract_movable_with_stats(
            st_doc, unit=MoveUnit.SUBTREE, after_days=7, today=date(2026, 10, 10)
        )
        self.assertEqual(
            (stats_sub.missing_done, stats_sub.too_recent, stats_sub.open_children),
            (2, 1, 1),
        )
        _, stats_line = _extract_movable_with_stats(
            st_doc, unit=MoveUnit.LINE, after_days=7, today=date(2026, 10, 10)
        )
        self.assertEqual((stats_line.missing_done, stats_line.too_recent), (2, 1))

        # 見出しが最終行の done ファイル（content_start == len(lines) 境界）
        only_h_done = build_updated_done_lines(
            ["# Only"], extract_movable_entries(parse_document(["# New", "[x] a"]))
        )
        self.assertEqual(only_h_done, ["# Only", "", "# New", "[x] a"])


class TestMoverFileOperations(unittest.TestCase):
    """ファイル操作・事前検証・シンボリックリンク・異常系モックのテスト。"""

    def test_end_to_end_move_crlf_and_permissions(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "todo.altodo"
            done = Path(td) / "todo_done.altodo"
            src.write_bytes(b"# Work\r\n[ ] open\r\n[x] done task\r\n")
            os.chmod(src, 0o640)

            plan = plan_move_done(str(src))
            moved = execute_move_done(plan)
            self.assertEqual(moved, 1)
            self.assertEqual(src.read_bytes(), b"# Work\r\n[ ] open\r\n")
            # #4: 新規 done は元ファイルの CRLF と umask 適用モードを引き継ぐ
            self.assertEqual(done.read_bytes(), b"# Work\r\n[x] done task\r\n")
            self.assertEqual(stat.S_IMODE(os.stat(src).st_mode), 0o640)
            u = os.umask(0o022)
            os.umask(u)
            self.assertEqual(stat.S_IMODE(os.stat(done).st_mode), 0o666 & ~u)

    def test_bom_trailing_newline_and_concurrent_edit_detection(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            # #3 & #14: BOM 保持・末尾改行なし保持
            src = Path(td) / "bom.altodo"
            done = Path(td) / "bom_done.altodo"
            src.write_bytes(b"\xef\xbb\xbf# Head\n[x] done\n[ ] open")
            plan = plan_move_done(str(src))
            self.assertEqual(execute_move_done(plan), 1)
            self.assertEqual(src.read_bytes(), b"\xef\xbb\xbf# Head\n[ ] open")
            self.assertEqual(done.read_bytes(), b"\xef\xbb\xbf# Head\n[x] done\n")

            # #7: 読み込み後の外部変更を検知して中止する
            src2 = Path(td) / "race.altodo"
            done2 = Path(td) / "race_done.altodo"
            src2.write_text("[x] done\n[ ] open\n", encoding="utf-8")
            plan2 = plan_move_done(str(src2))
            src2.write_text("[x] done\n[ ] open\n[ ] edited concurrently\n", encoding="utf-8")
            with self.assertRaises(FileOperationError):
                execute_move_done(plan2)
            self.assertFalse(done2.exists())

    def test_zero_movable_does_not_create_done_file(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "todo.altodo"
            done = Path(td) / "todo_done.altodo"
            src.write_text("[ ] still open\n", encoding="utf-8")
            plan = plan_move_done(str(src))
            self.assertEqual(execute_move_done(plan), 0)
            self.assertFalse(done.exists())

    def test_symlink_preserves_link_and_replaces_target(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            real_src = Path(td) / "real_todo.altodo"
            link_src = Path(td) / "link_todo.altodo"
            real_done = Path(td) / "real_done.altodo"
            link_done = Path(td) / "link_done.altodo"
            real_src.write_text("[x] moved\n[ ] kept\n", encoding="utf-8")
            real_done.write_text("[x] old\n", encoding="utf-8")
            os.symlink(real_src, link_src)
            os.symlink(real_done, link_done)

            plan = plan_move_done(str(link_src), done_file=str(link_done))
            self.assertEqual(execute_move_done(plan), 1)
            # シンボリックリンク自体が破壊されていないこと
            self.assertTrue(link_src.is_symlink())
            self.assertTrue(link_done.is_symlink())
            self.assertEqual(real_src.read_text(encoding="utf-8"), "[ ] kept\n")
            self.assertEqual(
                real_done.read_text(encoding="utf-8"), "[x] old\n[x] moved\n"
            )

    def test_precondition_errors(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "todo.altodo"
            src.write_text("[x] done\n", encoding="utf-8")

            # 未存在
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(str(Path(td) / "missing.altodo"), str(Path(td) / "out.altodo"))

            # 標準入力 - 拒否
            with self.assertRaises(CliUsageError):
                validate_move_preconditions("-", str(Path(td) / "out.altodo"))

            # ディレクトリ指定
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(td, str(Path(td) / "out.altodo"))

            # 同一ファイル（直接およびシンボリックリンク経由）
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(str(src), str(src))
            same_link = Path(td) / "alias.altodo"
            os.symlink(src, same_link)
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(str(src), str(same_link))

            # 壊れたシンボリックリンク
            broken = Path(td) / "broken.altodo"
            os.symlink(Path(td) / "no_such_target", broken)
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(str(broken), str(Path(td) / "out.altodo"))
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(str(src), str(broken))

            # done ファイル名ガード
            already_done = Path(td) / "todo_done.altodo"
            already_done.write_text("[x] x\n", encoding="utf-8")
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(
                    str(already_done), str(Path(td) / "archive.altodo")
                )
            # --allow-done-file で許可
            validate_move_preconditions(
                str(already_done),
                str(Path(td) / "archive.altodo"),
                allow_done_file=True,
            )

            # 読み取り専用ファイル（mode 0444）
            ro_src = Path(td) / "ro.altodo"
            ro_src.write_text("[x] a\n", encoding="utf-8")
            os.chmod(ro_src, 0o444)
            try:
                with self.assertRaises(MovePreconditionError):
                    validate_move_preconditions(str(ro_src), str(Path(td) / "ro_done.altodo"))
            finally:
                os.chmod(ro_src, 0o644)

            # 親ディレクトリ未存在・読み取り専用ディレクトリ
            with self.assertRaises(MovePreconditionError):
                validate_move_preconditions(
                    str(src), str(Path(td) / "no_dir" / "out.altodo")
                )
            ro_dir = Path(td) / "ro_dir"
            ro_dir.mkdir()
            os.chmod(ro_dir, 0o555)
            try:
                with self.assertRaises(MovePreconditionError):
                    validate_move_preconditions(str(src), str(ro_dir / "out.altodo"))
            finally:
                os.chmod(ro_dir, 0o755)

    def test_partial_failure_handling_and_temp_cleanup(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "todo.altodo"
            done = Path(td) / "todo_done.altodo"
            src.write_text("[x] a\n[ ] b\n", encoding="utf-8")

            # ケース 1: done 書き込み失敗 → 両方無変更・一時ファイル残存なし
            plan = plan_move_done(str(src))
            with mock.patch("os.replace", side_effect=OSError("disk full")):
                with self.assertRaises(FileOperationError):
                    execute_move_done(plan)
            self.assertEqual(src.read_text(encoding="utf-8"), "[x] a\n[ ] b\n")
            self.assertFalse(done.exists())
            leftovers = [p.name for p in Path(td).iterdir() if p.name.startswith(".altodo_tmp_")]
            self.assertEqual(leftovers, [])

            # ケース 2: done 成功後に元ファイル書き込み失敗 → done 保持、元未更新、復旧ヒント付き
            real_replace = os.replace
            calls = {"n": 0}

            def fail_second_replace(a: str, b: str) -> None:
                calls["n"] += 1
                if calls["n"] == 2:
                    raise OSError("source replace failed")
                real_replace(a, b)

            with mock.patch("os.replace", side_effect=fail_second_replace):
                with self.assertRaises(PartialMoveError) as cm:
                    execute_move_done(plan)
            self.assertEqual(cm.exception.exit_code, int(ExitCode.PARTIAL_FAILURE))
            self.assertEqual(cm.exception.source_path, str(src))
            self.assertEqual(cm.exception.done_path, str(done))
            self.assertIn("更新済み", cm.exception.message)
            self.assertIsNotNone(cm.exception.hint)
            self.assertEqual(done.read_text(encoding="utf-8"), "[x] a\n")
            self.assertEqual(src.read_text(encoding="utf-8"), "[x] a\n[ ] b\n")

            # N3: 既定（dedup=False）では同文・同日の別タスクを捨てず追記する
            same_day_plan = plan_move_done(str(src))
            self.assertEqual(same_day_plan.deduplicated_count, 0)
            self.assertEqual(same_day_plan.new_done_lines, ("[x] a", "[x] a"))

            # N2: 途中失敗後の --dedup 再実行で done へ二重追記せず元ファイルのみ削除（冪等性）
            self.assertIn("--dedup", cm.exception.hint)
            retry_plan = plan_move_done(str(src), dedup=True)
            self.assertEqual(retry_plan.deduplicated_count, 1)
            self.assertEqual(retry_plan.new_done_lines, ("[x] a",))
            replace_calls: list[str] = []

            def track_replace(a: str, b: str) -> None:
                replace_calls.append(b)
                real_replace(a, b)

            with mock.patch("os.replace", side_effect=track_replace):
                moved_retry = execute_move_done(retry_plan)
            self.assertEqual(moved_retry, 1)
            # done ファイルは再書き込みを省略し、元ファイルのみ置換
            self.assertEqual(len(replace_calls), 1)
            self.assertEqual(done.read_text(encoding="utf-8"), "[x] a\n")
            self.assertEqual(src.read_text(encoding="utf-8"), "[ ] b\n")

            # 全件重複スキップ時に元ファイル書き込みのみ失敗した場合は done 更新済み文言を出さない
            src.write_text("[x] a\n[ ] b\n", encoding="utf-8")
            retry_fail_plan = plan_move_done(str(src), dedup=True)
            with mock.patch("os.replace", side_effect=OSError("src failed")):
                with self.assertRaises(FileOperationError) as cm2:
                    execute_move_done(retry_fail_plan)
            self.assertNotIn("更新済み", cm2.exception.message)

    def test_dedup_trailing_entries_and_section_boundaries(self) -> None:
        # _dedup_trailing_entries の全境界検証
        self.assertEqual(_dedup_trailing_entries([], [["[x] a"]]), (["[x] a"], 0))
        self.assertEqual(_dedup_trailing_entries(["[x] a"], []), ([], 0))
        # c_len == ex_len で完全一致
        self.assertEqual(_dedup_trailing_entries(["[x] a"], [["[x] a"]]), ([], 1))
        # c_len > ex_len の 2 件うち先頭 1 件のみ末尾一致
        self.assertEqual(
            _dedup_trailing_entries(["[x] a"], [["[x] a"], ["[x] b"]]),
            (["[x] b"], 1),
        )
        # 2 件連続で末尾一致
        self.assertEqual(
            _dedup_trailing_entries(
                ["[x] old", "[x] a", "[x] b"], [["[x] a"], ["[x] b"]]
            ),
            ([], 2),
        )
        # 末尾不一致
        self.assertEqual(
            _dedup_trailing_entries(["[x] old"], [["[x] a"]]),
            (["[x] a"], 0),
        )

        # 見出し付きセクション＋見出しあり done 先頭の見出しなし領域の dedup=False / dedup=True 比較
        src_doc = parse_document(
            [
                "[x] h1",
                "[x] h2",
                "# Work",
                "[x] w1",
                "    detail",
                "[x] w2",
            ]
        )
        entries = extract_movable_entries(src_doc)
        done_existing = [
            "[x] h1",
            "",
            "# Work",
            "",
            "[x] w1",
            "    detail",
        ]
        # dedup=False（既定）: 同文タスクも捨てずに全件追記
        no_dedup_lines, no_dedup_cnt = _build_updated_done_lines_with_dedup(
            done_existing, entries, dedup=False
        )
        self.assertEqual(no_dedup_cnt, 0)
        self.assertEqual(no_dedup_lines.count("[x] h1"), 2)
        self.assertEqual(no_dedup_lines.count("[x] w1"), 2)

        # dedup=True: 末尾一致 2 件をスキップ
        updated, dedup = _build_updated_done_lines_with_dedup(
            done_existing, entries, dedup=True
        )
        self.assertEqual(dedup, 2)
        self.assertEqual(
            updated,
            [
                "[x] h1",
                "[x] h2",
                "",
                "# Work",
                "",
                "[x] w1",
                "    detail",
                "[x] w2",
            ],
        )
        # すでに全件が末尾に一致していれば done 行リスト無変更
        updated2, dedup2 = _build_updated_done_lines_with_dedup(
            updated, entries, dedup=True
        )
        self.assertEqual(dedup2, 4)
        self.assertEqual(updated2, updated)


if __name__ == "__main__":
    unittest.main()
