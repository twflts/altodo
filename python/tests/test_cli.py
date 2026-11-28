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
                f"Moved 0 task(s) to {done}\n",
            )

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

        # __all__ に列挙された全公開シンボルがモジュールに実在すること
        sys.path.insert(0, str(CLI_PATH.parent))
        import altodo

        for name in altodo.__all__:
            self.assertTrue(hasattr(altodo, name), f"missing __all__ symbol: {name}")


if __name__ == "__main__":
    unittest.main()
