"""python/altodo.py の E2E CLI・回帰・性能テスト。"""

from __future__ import annotations

import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
CLI_PATH = REPO_ROOT / "python" / "altodo.py"
TESTFILES_DIR = REPO_ROOT / "testfiles"


def run_cli(
    args: list[str], *, stdin_bytes: bytes | None = None
) -> subprocess.CompletedProcess[bytes]:
    """python/altodo.py をサブプロセスで実行する。"""
    return subprocess.run(
        [sys.executable, str(CLI_PATH), *args],
        input=stdin_bytes,
        capture_output=True,
        check=False,
    )


class TestCliEndToEnd(unittest.TestCase):
    """CLI サブコマンド・終了コード・標準入出力の E2E テスト。"""

    def test_filter_stdin_and_shortcuts(self) -> None:
        sample = (
            "# Work (v2)\n"
            "[ ] ! open task #dev @alice -> 2026-10-10\n"
            "    detail line\n"
            "[@] + progress task #ops @bob\n"
            "[x] done task #dev #done:2026-10-08\n"
        ).encode("utf-8")

        # 状態ブラケット表記 [ ],[@] + コンテキスト none
        res = run_cli(
            ["filter", "-", "-s", "[ ],[@]", "-c", "none"],
            stdin_bytes=sample,
        )
        self.assertEqual(res.returncode, 0, res.stderr.decode())
        self.assertEqual(
            res.stdout.decode("utf-8"),
            "[ ] ! open task #dev @alice -> 2026-10-10\n"
            "[@] + progress task #ops @bob\n",
        )

        # 簡易オプション --heading に括弧を含んでも式誤認しない + -n
        res_h = run_cli(
            ["filter", "--heading", r"Work \(v2\)", "--priority", "-n", "-c", "heading-only"],
            stdin_bytes=sample,
        )
        self.assertEqual(res_h.returncode, 0, res_h.stderr.decode())
        self.assertEqual(
            res_h.stdout.decode("utf-8"),
            "1:# Work (v2)\n2:[ ] ! open task #dev @alice -> 2026-10-10\n",
        )

        # --due / --done-date / --today / --count
        res_cnt = run_cli(
            ["filter", "--due", "today", "--today", "2026-10-10", "--count"],
            stdin_bytes=sample,
        )
        self.assertEqual(res_cnt.returncode, 0)
        self.assertEqual(res_cnt.stdout.decode("utf-8"), "1\n")

        # 0 マッチでも終了コード 0、出力空
        res_zero = run_cli(
            ["filter", "-p", "waiting"],
            stdin_bytes=sample,
        )
        self.assertEqual(res_zero.returncode, 0)
        self.assertEqual(res_zero.stdout, b"")

        # --combine or + --invert
        res_or = run_cli(
            ["filter", "--tag", "ops", "--done-date", "2026-10-08", "--combine", "or", "-c", "none"],
            stdin_bytes=sample,
        )
        self.assertEqual(res_or.returncode, 0)
        self.assertEqual(len(res_or.stdout.decode("utf-8").splitlines()), 2)

    def test_move_done_cli_silent_verbose_and_dry_run(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            src = Path(td) / "todo.altodo"
            done = Path(td) / "todo_done.altodo"
            src.write_text("# Sec\n[ ] open\n[x] finished\n", encoding="utf-8")

            # --dry-run -v: ファイル無変更
            res_dry = run_cli(["move-done", str(src), "--dry-run", "-v"])
            self.assertEqual(res_dry.returncode, 0, res_dry.stderr.decode())
            self.assertIn("[dry-run] Would move 1 task(s)", res_dry.stdout.decode())
            self.assertIn("[x] finished", res_dry.stdout.decode())
            self.assertFalse(done.exists())

            # 通常実行: 標準出力は空（サイレント）
            res_run = run_cli(["move-done", str(src)])
            self.assertEqual(res_run.returncode, 0, res_run.stderr.decode())
            self.assertEqual(res_run.stdout, b"")
            self.assertTrue(done.exists())
            self.assertEqual(done.read_text(encoding="utf-8"), "# Sec\n[x] finished\n")

            # -v 付き再実行（0 件）
            res_v = run_cli(["move-done", str(src), "-v"])
            self.assertEqual(res_v.returncode, 0)
            self.assertEqual(
                res_v.stdout.decode("utf-8"),
                "Moved 0 task(s) (no files modified)\n",
            )

    def test_lint_print_tag_multi_file_quiet_version_and_warnings(self) -> None:
        # --version および allow_abbrev=False（#22）
        res_ver = run_cli(["--version"])
        self.assertEqual(res_ver.returncode, 0)
        self.assertIn("0.1.0", res_ver.stdout.decode())
        res_abbr = run_cli(["move-done", "a.altodo", "--done", "b.altodo"])
        self.assertEqual(res_abbr.returncode, 2)

        # lint サブコマンド（全 8 種の問題検出と正常ファイルの exit 0）
        bad_doc = (
            "[x] missing done #id:dup-1\n"
            "[ ] open with done #done:2026-01-01 #id:dup-1 #dep:no-such\n"
            "  [ ] bad indent\n"
            "\t[ ] tab task\n"
            "[X] upper task\n"
            "[ ]nospace\n"
            "[x] comment fence #done:2026-01-01\n"
            "    ```\n"
            "    unclosed\n"
            "\n"
            "```\n"
            "unclosed top fence\n"
        ).encode("utf-8")
        res_lint = run_cli(["lint", "-"], stdin_bytes=bad_doc)
        self.assertEqual(res_lint.returncode, 1)
        out_lint = res_lint.stdout.decode("utf-8")
        for code in (
            "done-missing-timestamp",
            "open-with-done-tag",
            "duplicate-id",
            "dangling-dep",
            "invalid-indent",
            "invalid-task-syntax",
            "unclosed-comment-fence",
            "unclosed-code-fence",
        ):
            self.assertIn(code, out_lint, f"missing lint code: {code}")

        res_lint_ok = run_cli(
            ["lint", "-"], stdin_bytes=b"[ ] ok #id:T1\n[x] done #done:2026-01-01 #dep:T1\n"
        )
        self.assertEqual(res_lint_ok.returncode, 0, res_lint_ok.stdout.decode())
        self.assertEqual(res_lint_ok.stdout, b"")

        # 複数ファイル + --print-tag id + -q + #10 曖昧パターン警告 + move-done -v スキップ理由
        with tempfile.TemporaryDirectory() as td:
            f1 = Path(td) / "a.altodo"
            f2 = Path(td) / "b.altodo"
            f1.write_text(
                "[ ] task1 #id:T20261128-1\n"
                "[x] no_done\n"
                "[x] recent #done:2026-10-09\n"
                "[x] parent_open\n"
                "    [ ] child_open\n",
                encoding="utf-8",
            )
            f2.write_text("[x] task2 #id:T20261128-2 #done:2026-10-01\n", encoding="utf-8")

            res_pt = run_cli(["filter", str(f1), str(f2), "--print-tag", "id"])
            self.assertEqual(res_pt.returncode, 0, res_pt.stderr.decode())
            self.assertEqual(
                res_pt.stdout.decode("utf-8").splitlines(),
                ["T20261128-1", "T20261128-2"],
            )

            # -q: マッチあり exit 0 / 0 件 exit 1
            self.assertEqual(run_cli(["filter", str(f1), "-q", "-p", "open"]).returncode, 0)
            self.assertEqual(run_cli(["filter", str(f1), "-q", "-p", "waiting"]).returncode, 1)

            # #10: 未クォートの text:foo or tag:x は警告を stderr に出す
            res_warn = run_cli(["filter", str(f1), "-p", "text:foo or tag:x"])
            self.assertEqual(res_warn.returncode, 0)
            self.assertIn("warning:", res_warn.stderr.decode("utf-8"))

            # move-done --dry-run -v でスキップ理由を表示
            res_skip = run_cli(
                ["move-done", str(f1), "--after-days", "7", "--today", "2026-10-10", "--dry-run", "-v"]
            )
            self.assertEqual(res_skip.returncode, 0)
            skip_out = res_skip.stdout.decode("utf-8")
            self.assertIn("Skipped 3 finished task(s):", skip_out)
            self.assertIn("1 with unfinished child", skip_out)
            self.assertIn("1 missing #done", skip_out)
            self.assertIn("1 too recent", skip_out)

    def test_exit_codes_1_and_2_and_no_traceback(self) -> None:
        # 終了コード 2: サブコマンドなし・条件なし・構文誤り・move-done -
        for argv in (
            [],
            ["filter", "-"],
            ["filter", "-", "-p", "not:open,done"],
            ["filter", "-", "-p", "due-date:between:2026-10-10:2026-10-01"],
            ["filter", "-", "--today", "2026-02-30", "-p", "open"],
            ["filter", "-", "--week-start", "9", "-p", "open"],
            ["move-done", "-"],
            ["move-done", "foo.altodo", "--done-suffix", "../bad"],
            ["move-done", "foo.altodo", "--after-days", "-1"],
        ):
            res = run_cli(argv, stdin_bytes=b"[ ] a\n")
            self.assertEqual(res.returncode, 2, f"argv={argv} stderr={res.stderr.decode()}")
            self.assertNotIn(b"Traceback", res.stderr)

        # 終了コード 1: 未存在ファイル・不正 UTF-8・NUL 含有
        res_missing = run_cli(["filter", "/nonexistent_altodo_12345.altodo", "-p", "open"])
        self.assertEqual(res_missing.returncode, 1)
        self.assertNotIn(b"Traceback", res_missing.stderr)

        res_bad_utf8 = run_cli(["filter", "-", "-p", "open"], stdin_bytes=b"\xff\xfe")
        self.assertEqual(res_bad_utf8.returncode, 1)
        self.assertNotIn(b"Traceback", res_bad_utf8.stderr)

        res_nul = run_cli(["filter", "-", "-p", "open"], stdin_bytes=b"[ ] a\x00b\n")
        self.assertEqual(res_nul.returncode, 1)
        self.assertNotIn(b"Traceback", res_nul.stderr)

    def test_broken_pipe_exits_cleanly(self) -> None:
        # 大量出力を途中でパイプ切断しても Traceback を出さない
        big_input = ("[ ] task line\n" * 5000).encode("utf-8")
        with subprocess.Popen(
            [sys.executable, str(CLI_PATH), "filter", "-", "-p", "open", "-c", "none"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        ) as proc:
            assert (
                proc.stdin is not None
                and proc.stdout is not None
                and proc.stderr is not None
            )
            proc.stdin.write(big_input)
            proc.stdin.close()
            # 先頭 1 行だけ読んで stdout を閉じる
            first_line = proc.stdout.readline()
            self.assertEqual(first_line, b"[ ] task line\n")
            proc.stdout.close()
            stderr_data = proc.stderr.read()
            proc.stderr.close()
            proc.wait(timeout=5)
            self.assertNotIn(b"Traceback", stderr_data)

    def test_regression_on_repository_testfiles(self) -> None:
        altodo_files = sorted(TESTFILES_DIR.glob("*.altodo"))
        self.assertGreater(len(altodo_files), 0)
        for sample in altodo_files:
            res = run_cli(["filter", str(sample), "-p", "task", "--count"])
            self.assertEqual(
                res.returncode,
                0,
                f"{sample.name} failed: {res.stderr.decode()}",
            )
            count = int(res.stdout.decode("utf-8").strip())
            self.assertGreaterEqual(count, 0)

    def test_performance_on_large_file(self) -> None:
        large_src = TESTFILES_DIR / "generated" / "test-large.altodo"
        if not large_src.exists():
            self.skipTest("testfiles/generated/test-large.altodo が存在しません")
        with tempfile.TemporaryDirectory() as td:
            copied = Path(td) / "large.altodo"
            shutil.copy2(large_src, copied)

            t0 = time.perf_counter()
            res_f = run_cli(["filter", str(copied), "-p", "tag:work", "-c", "heading-only"])
            dt_filter = time.perf_counter() - t0
            self.assertEqual(res_f.returncode, 0, res_f.stderr.decode())
            self.assertLess(dt_filter, 2.0, f"filter took {dt_filter:.3f}s")

            t1 = time.perf_counter()
            res_m = run_cli(["move-done", str(copied)])
            dt_move = time.perf_counter() - t1
            self.assertEqual(res_m.returncode, 0, res_m.stderr.decode())
            self.assertLess(dt_move, 2.0, f"move-done took {dt_move:.3f}s")

    def test_standalone_single_file_distribution(self) -> None:
        """altodo.py 単体のみを別ディレクトリへコピーして実行・__all__ 検証ができること。"""
        with tempfile.TemporaryDirectory() as td:
            standalone = Path(td) / "altodo.py"
            shutil.copy2(CLI_PATH, standalone)
            sample = Path(td) / "todo.altodo"
            sample.write_text("# Sec\n[ ] open\n[x] done\n", encoding="utf-8")

            res_f = subprocess.run(
                [sys.executable, str(standalone), "filter", str(sample), "-s", "[ ]", "-c", "none"],
                capture_output=True,
                check=False,
            )
            self.assertEqual(res_f.returncode, 0, res_f.stderr.decode())
            self.assertEqual(res_f.stdout.decode("utf-8"), "[ ] open\n")

            res_m = subprocess.run(
                [sys.executable, str(standalone), "move-done", str(sample)],
                capture_output=True,
                check=False,
            )
            self.assertEqual(res_m.returncode, 0, res_m.stderr.decode())
            self.assertEqual(
                (Path(td) / "todo_done.altodo").read_text(encoding="utf-8"),
                "# Sec\n[x] done\n",
            )

    def test_lint_cross_file_ref_ignore_and_dedup_cli(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            todo = Path(td) / "project.altodo"
            done = Path(td) / "project_done.altodo"
            todo.write_text(
                "[ ] open #id:T2 #dep:T1\n[ ] orphan #dep:NOPE\n",
                encoding="utf-8",
            )
            # done 側には T1 と、done 側固有の lint 問題（#done 欠落）を含める
            done.write_text(
                "[x] finished #id:T1\n",
                encoding="utf-8",
            )

            # 単体 lint: T1 と NOPE の 2 件が dangling-dep
            r_single = run_cli(["lint", str(todo)])
            self.assertEqual(r_single.returncode, 1)
            self.assertEqual(len(r_single.stdout.decode("utf-8").splitlines()), 2)

            # --ref で done を渡すと T1 は解決され、done 側の done-missing-timestamp は出ない
            r_ref = run_cli(["lint", str(todo), "--ref", str(done)])
            self.assertEqual(r_ref.returncode, 1)
            out_ref = r_ref.stdout.decode("utf-8")
            self.assertIn("NOPE", out_ref)
            self.assertNotIn("T1", out_ref)
            self.assertNotIn("done-missing-timestamp", out_ref)

            # --ignore dangling-dep で終了コード 0 を維持
            r_ign = run_cli(
                ["lint", str(todo), "--ref", str(done), "--ignore", "dangling-dep"]
            )
            self.assertEqual(r_ign.returncode, 0)
            self.assertEqual(r_ign.stdout, b"")

            # 未知の --ignore コードは終了コード 2
            r_bad_ign = run_cli(["lint", str(todo), "--ignore", "no-such-code"])
            self.assertEqual(r_bad_ign.returncode, 2)

            # N3: 既定では同文・同日タスクを捨てずに追記する
            src_same = Path(td) / "same.altodo"
            done_same = Path(td) / "same_done.altodo"
            src_same.write_text("# H\n[x] review #done:2026-01-01\n[ ] b\n", encoding="utf-8")
            done_same.write_text("# H\n[x] review #done:2026-01-01\n", encoding="utf-8")
            r_same = run_cli(["move-done", str(src_same)])
            self.assertEqual(r_same.returncode, 0)
            self.assertEqual(
                done_same.read_text(encoding="utf-8"),
                "# H\n[x] review #done:2026-01-01\n[x] review #done:2026-01-01\n",
            )

            # --dedup 指定時のみ重複スキップ表示（--dry-run -v および -v）
            src2 = Path(td) / "m.altodo"
            done2 = Path(td) / "m_done.altodo"
            src2.write_text("# H\n[x] a\n[ ] b\n", encoding="utf-8")
            done2.write_text("# H\n[x] a\n", encoding="utf-8")
            r_dry = run_cli(["move-done", str(src2), "--dedup", "--dry-run", "-v"])
            self.assertEqual(r_dry.returncode, 0)
            self.assertIn("would skip duplicate append", r_dry.stdout.decode("utf-8"))
            r_run = run_cli(["move-done", str(src2), "--dedup", "-v"])
            self.assertEqual(r_run.returncode, 0)
            self.assertIn("skipped duplicate append", r_run.stdout.decode("utf-8"))
            self.assertEqual(done2.read_text(encoding="utf-8"), "# H\n[x] a\n")
            self.assertEqual(src2.read_text(encoding="utf-8"), "# H\n[ ] b\n")

    def test_n4_to_n8_and_requests_7_to_9_cli(self) -> None:
        import json as _json
        import os as _os
        from unittest import mock as _mock
        from io import StringIO
        import altodo as _altodo

        with tempfile.TemporaryDirectory() as td:
            # N7: [~] の cancelled-missing-timestamp を個別 --ignore 可能
            f_n7 = Path(td) / "n7.altodo"
            f_n7.write_text("[x] done no ts\n[~] cancel no ts\n", encoding="utf-8")
            r_n7_all = run_cli(["lint", str(f_n7)])
            self.assertEqual(r_n7_all.returncode, 1)
            out_n7 = r_n7_all.stdout.decode("utf-8")
            self.assertIn("done-missing-timestamp", out_n7)
            self.assertIn("cancelled-missing-timestamp", out_n7)
            r_n7_ign = run_cli(
                ["lint", str(f_n7), "--ignore", "cancelled-missing-timestamp"]
            )
            self.assertEqual(r_n7_ign.returncode, 1)
            self.assertNotIn("cancelled-missing-timestamp", r_n7_ign.stdout.decode("utf-8"))
            self.assertIn("done-missing-timestamp", r_n7_ign.stdout.decode("utf-8"))

            # N8: -q 複数ファイルで先頭一致しても後続未存在ファイルのエラーを報告
            f_ok = Path(td) / "ok.altodo"
            f_ok.write_text("[ ] match #t\n", encoding="utf-8")
            f_missing = Path(td) / "missing.altodo"
            r_n8 = run_cli(["filter", str(f_ok), str(f_missing), "--tag", "t", "-q"])
            self.assertEqual(r_n8.returncode, 1)

            # 要望 7: lint 規約オプション CLI
            f_rules = Path(td) / "rules.altodo"
            f_rules.write_text(
                "# H\n"
                "[ ] root1 #id:T20261128-1\n"
                "    [ ] child\n"
                "        [ ] too deep\n"
                "[ ] root2 bad id #id:BAD\n",
                encoding="utf-8",
            )
            r_rules = run_cli(
                [
                    "lint",
                    str(f_rules),
                    "--max-depth",
                    "1",
                    "--max-line-length",
                    "20",
                    "--max-roots-per-heading",
                    "1",
                    "--require-id",
                    "roots",
                    "--id-pattern",
                    r"T\d{8}-\d+",
                ]
            )
            self.assertEqual(r_rules.returncode, 1)
            out_rules = r_rules.stdout.decode("utf-8")
            for code in (
                "max-depth-exceeded",
                "line-too-long",
                "too-many-roots-per-heading",
                "invalid-id-format",
            ):
                self.assertIn(code, out_rules)
            # M2: --require-id 不正値は日本語エラー（終了コード 2）で統一
            r_bad_req = run_cli(["lint", str(f_rules), "--require-id", "bogus"])
            self.assertEqual(r_bad_req.returncode, 2)
            self.assertIn("roots または all", r_bad_req.stderr.decode("utf-8"))

            # 要望 8: filter --count-by
            f_cb = Path(td) / "cb.altodo"
            f_cb.write_text(
                "[ ] a @Alice #prio:high\n[@] b @Bob #prio:low\n[x] c @Bob #prio:high #done:2026-01-01\n",
                encoding="utf-8",
            )
            r_cb_st = run_cli(["filter", str(f_cb), "--count-by", "state"])
            self.assertEqual(r_cb_st.returncode, 0)
            self.assertEqual(
                r_cb_st.stdout.decode("utf-8"),
                "open\t1\nprogress\t1\ndone\t1\n",
            )
            r_cb_p = run_cli(["filter", str(f_cb), "--count-by", "person"])
            self.assertEqual(r_cb_p.returncode, 0)
            self.assertEqual(r_cb_p.stdout.decode("utf-8"), "Bob\t2\nAlice\t1\n")
            r_cb_t = run_cli(["filter", str(f_cb), "--count-by", "tag:prio"])
            self.assertEqual(r_cb_t.returncode, 0)
            self.assertEqual(r_cb_t.stdout.decode("utf-8"), "high\t2\nlow\t1\n")
            r_cb_conflict = run_cli(
                ["filter", str(f_cb), "--count-by", "state", "--count"]
            )
            self.assertEqual(r_cb_conflict.returncode, 2)

            # N5 & 要望 9: move-done --json（dry-run・正常・エラー・途中失敗 exit 3）
            f_mv = Path(td) / "mv.altodo"
            f_mv.write_text("# H\n[x] done 1 #done:2026-01-01\n[ ] open\n", encoding="utf-8")
            r_json_dry = run_cli(["move-done", str(f_mv), "--dry-run", "--json"])
            self.assertEqual(r_json_dry.returncode, 0)
            j_dry = _json.loads(r_json_dry.stdout.decode("utf-8"))
            self.assertEqual((j_dry["status"], j_dry["dry_run"], j_dry["moved"], j_dry["files_modified"]), ("ok", True, 1, False))

            # 途中失敗（終了コード 3 + JSON partial_failure）を in-process main() で検証
            real_replace = _os.replace
            calls = {"n": 0}

            def fail_second(a: str, b: str) -> None:
                calls["n"] += 1
                if calls["n"] == 2:
                    raise OSError("disk error")
                real_replace(a, b)

            buf_out = StringIO()
            with (
                _mock.patch("os.replace", side_effect=fail_second),
                _mock.patch.object(sys, "stdout", buf_out),
            ):
                rc_partial = _altodo.main(["move-done", str(f_mv), "--json"])
            self.assertEqual(rc_partial, 3)
            j_partial = _json.loads(buf_out.getvalue())
            self.assertEqual(j_partial["status"], "partial_failure")
            self.assertEqual(j_partial["exit_code"], 3)
            self.assertTrue(j_partial["done_written"])

            # --dedup --json で冪等復旧
            r_json_rec = run_cli(["move-done", str(f_mv), "--dedup", "--json"])
            self.assertEqual(r_json_rec.returncode, 0)
            j_rec = _json.loads(r_json_rec.stdout.decode("utf-8"))
            self.assertEqual((j_rec["status"], j_rec["moved"], j_rec["deduplicated"]), ("ok", 1, 1))

            # エラー時の --json（未存在ファイル = 終了コード 1）
            r_json_err = run_cli(["move-done", str(f_missing), "--json"])
            self.assertEqual(r_json_err.returncode, 1)
            j_err = _json.loads(r_json_err.stdout.decode("utf-8"))
            self.assertEqual((j_err["status"], j_err["exit_code"], j_err["done_written"]), ("error", 1, False))

        # __all__ に列挙された全公開シンボルがモジュールに実在すること
        sys.path.insert(0, str(CLI_PATH.parent))
        import altodo

        for name in altodo.__all__:
            self.assertTrue(hasattr(altodo, name), f"missing __all__ symbol: {name}")


if __name__ == "__main__":
    unittest.main()
