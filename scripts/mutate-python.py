#!/usr/bin/env python3
"""Python 単一ファイル CLI (python/altodo.py) 純粋ロジック用 AST 変異テストランナー。

必ず mutation_sandbox.py 内のプロジェクト複製上で実行すること。
各ワーカーは独立した一時ディレクトリへコピーした python/altodo.py を変異させて
該当セクションの単体テストを実行する。
"""

from __future__ import annotations

import argparse
import ast
import concurrent.futures
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path

TARGET_FILE = "python/altodo.py"

# セクション別の純粋ロジック関数（OS / ファイルシステム依存関数は除外）と対応テスト
SECTION_FUNCTIONS: dict[str, tuple[list[str], set[str]]] = {
    "parser": (
        ["test_parser"],
        {
            "is_strict_int",
            "validate_date_format",
            "parse_date_with_format",
            "split_altodo_text",
            "mask_inline_code",
            "parse_flags",
            "extract_tags",
            "extract_done_tag_value",
            "extract_persons",
            "extract_dates",
            "resolve_done_date",
            "_match_fence_open",
            "_is_fence_close",
            "_is_top_fence_close",
            "_detect_yaml_front_matter_lines",
            "_build_comment_fence_close_index",
            "_has_matching_comment_fence_close",
            "parse_document",
        },
    ),
    "dsl": (
        ["test_dsl"],
        {
            "_parse_non_neg_int",
            "_days_to_week_end",
            "_days_to_month_end",
            "_compile_date_condition",
            "_split_multi_values",
            "_line_has_tag",
            "_line_has_person",
            "_compare_numeric",
            "_compile_tag_value",
            "_compile_arg_pattern",
            "split_legacy_logic_args",
            "is_expression_syntax",
            "_tokenize_expression",
            "_compile_atom",
            "_unquote_single_arg",
            "_compile_legacy",
            "parse_state_option",
            "combine_predicates",
            "compute_display_lines",
            "count_matches",
            "validate_count_by",
            "count_by_group",
        },
    ),
    "mover": (
        ["test_mover"],
        {
            "validate_done_suffix",
            "validate_after_days",
            "resolve_default_done_path",
            "_find_subtree_end",
            "_find_line_unit_end",
            "_dedent_lines",
            "_check_range_after_days",
            "_extract_movable_with_stats",
            "build_updated_source_lines",
            "_detect_blank_after_heading_style",
            "_trim_trailing_blank_pos",
            "_dedup_trailing_entries",
            "_build_updated_done_lines_with_dedup",
            "build_updated_done_lines",
        },
    ),
    "lint": (
        ["test_parser"],
        {
            "validate_lint_ignore_codes",
            "validate_lint_rules",
            "_find_scc_map",
            "_collect_doc_id_and_dep_info",
            "_lint_local_checks",
            "lint_documents",
            "lint_document",
        },
    ),
}


@dataclass(frozen=True)
class Mutant:
    mutant_id: int
    section: str
    func_name: str
    lineno: int
    desc: str
    test_mods: tuple[str, ...]
    mutated_source: str


def _collect_mutants(
    source: str, selected_sections: list[str]
) -> list[Mutant]:
    tree = ast.parse(source)
    func_to_section: dict[str, tuple[str, tuple[str, ...]]] = {}
    for sec in selected_sections:
        test_mods, funcs = SECTION_FUNCTIONS[sec]
        for fn in funcs:
            func_to_section[fn] = (sec, tuple(test_mods))

    candidates: list[tuple[ast.AST, str, tuple[str, ...], str, int, str, object]] = []
    seen_nodes: set[int] = set()

    for node in tree.body:
        if isinstance(node, ast.FunctionDef) and node.name in func_to_section:
            sec, test_mods = func_to_section[node.name]
            for sub in ast.walk(node):
                nid = id(sub)
                if nid in seen_nodes:
                    continue
                seen_nodes.add(nid)
                lineno = getattr(sub, "lineno", node.lineno)

                if isinstance(sub, ast.Compare) and len(sub.ops) == 1:
                    op = sub.ops[0]
                    if isinstance(op, ast.Eq):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "== -> !=", ("cmp", ast.NotEq)))
                    elif isinstance(op, ast.NotEq):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "!= -> ==", ("cmp", ast.Eq)))
                    elif isinstance(op, ast.Lt):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "< -> <=", ("cmp", ast.LtE)))
                    elif isinstance(op, ast.LtE):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "<= -> <", ("cmp", ast.Lt)))
                    elif isinstance(op, ast.Gt):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "> -> >=", ("cmp", ast.GtE)))
                    elif isinstance(op, ast.GtE):
                        candidates.append((sub, sec, test_mods, node.name, lineno, ">= -> >", ("cmp", ast.Gt)))
                    elif isinstance(op, ast.In):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "in -> not in", ("cmp", ast.NotIn)))
                    elif isinstance(op, ast.NotIn):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "not in -> in", ("cmp", ast.In)))

                elif isinstance(sub, ast.BoolOp):
                    if isinstance(sub.op, ast.And):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "and -> or", ("bool", ast.Or)))
                    elif isinstance(sub.op, ast.Or):
                        candidates.append((sub, sec, test_mods, node.name, lineno, "or -> and", ("bool", ast.And)))

                elif (
                    isinstance(sub, ast.Return)
                    and isinstance(sub.value, ast.Constant)
                    and isinstance(sub.value.value, bool)
                ):
                    new_val = not sub.value.value
                    candidates.append(
                        (
                            sub,
                            sec,
                            test_mods,
                            node.name,
                            lineno,
                            f"return {sub.value.value} -> return {new_val}",
                            ("ret_bool", new_val),
                        )
                    )

    mutants: list[Mutant] = []
    for mid, (target, sec, test_mods, func_name, lineno, desc, action) in enumerate(
        candidates, start=1
    ):
        kind, payload = action  # type: ignore[misc]
        if kind == "cmp":
            assert isinstance(target, ast.Compare)
            orig_op = target.ops[0]
            target.ops[0] = payload()  # type: ignore[operator]
            mut_src = ast.unparse(tree) + "\n"
            target.ops[0] = orig_op
        elif kind == "bool":
            assert isinstance(target, ast.BoolOp)
            orig_op = target.op
            target.op = payload()  # type: ignore[operator]
            mut_src = ast.unparse(tree) + "\n"
            target.op = orig_op
        else:
            assert isinstance(target, ast.Return)
            assert isinstance(target.value, ast.Constant)
            orig_val = target.value.value
            target.value.value = payload
            mut_src = ast.unparse(tree) + "\n"
            target.value.value = orig_val

        mutants.append(
            Mutant(
                mutant_id=mid,
                section=sec,
                func_name=func_name,
                lineno=lineno,
                desc=desc,
                test_mods=test_mods,
                mutated_source=mut_src,
            )
        )

    return mutants


def _run_one_mutant(
    project_root: Path, mutant: Mutant, timeout_sec: float
) -> tuple[Mutant, str, str]:
    """独立した一時ディレクトリへ python/ をコピーし変異ファイルを適用してテストを実行する。"""
    with tempfile.TemporaryDirectory(prefix="altodo_mut_") as td:
        work_py = Path(td) / "python"
        shutil.copytree(project_root / "python", work_py)
        (work_py / "altodo.py").write_text(
            mutant.mutated_source, encoding="utf-8"
        )
        cmd = [
            sys.executable,
            "-B",
            "-m",
            "unittest",
            *mutant.test_mods,
        ]
        env = os.environ.copy()
        env["PYTHONPATH"] = f"{work_py}{os.pathsep}{work_py / 'tests'}"
        try:
            proc = subprocess.run(
                cmd,
                cwd=str(work_py / "tests"),
                env=env,
                capture_output=True,
                text=True,
                timeout=timeout_sec,
                check=False,
            )
        except subprocess.TimeoutExpired:
            return mutant, "timeout", "timed out"
        if proc.returncode == 0:
            return mutant, "survived", ""
        if re.search(
            r"(?:^|\n)(?:SyntaxError|IndentationError):", proc.stderr
        ):
            return mutant, "unviable", proc.stderr.strip().splitlines()[-1]
        return mutant, "killed", ""


def main() -> int:
    ap = argparse.ArgumentParser(
        description="altodo Python 単一ファイル AST 変異テストランナー"
    )
    ap.add_argument("--list", action="store_true", help="変異体一覧のみ表示する")
    ap.add_argument(
        "--section",
        choices=["parser", "dsl", "mover", "lint", "all"],
        default="all",
        help="対象セクション（既定: all）",
    )
    ap.add_argument(
        "--jobs",
        type=int,
        default=min(4, os.cpu_count() or 1),
        help="並列実行数",
    )
    ap.add_argument(
        "--timeout",
        type=float,
        default=5.0,
        help="1 変異体あたりのタイムアウト秒数",
    )
    args = ap.parse_args()

    project_root = Path.cwd()
    selected = (
        ["parser", "dsl", "mover", "lint"]
        if args.section == "all"
        else [args.section]
    )
    src = (project_root / TARGET_FILE).read_text(encoding="utf-8")
    mutants = _collect_mutants(src, selected)

    if args.list:
        for m in mutants:
            print(
                f"[{m.mutant_id:03d}] {TARGET_FILE}:{m.lineno} ({m.section}/{m.func_name}) {m.desc}"
            )
        print(f"Total mutants: {len(mutants)}")
        return 0

    t0 = time.perf_counter()
    counts = {
        "killed": 0,
        "timeout": 0,
        "survived": 0,
        "unviable": 0,
        "ignored": 0,
    }
    survivors: list[Mutant] = []
    unviables: list[tuple[Mutant, str]] = []

    with concurrent.futures.ThreadPoolExecutor(max_workers=args.jobs) as ex:
        futs = [
            ex.submit(_run_one_mutant, project_root, m, args.timeout)
            for m in mutants
        ]
        for fut in concurrent.futures.as_completed(futs):
            mutant, status, detail = fut.result()
            counts[status] += 1
            if status == "survived":
                survivors.append(mutant)
            elif status == "unviable":
                unviables.append((mutant, detail))

    elapsed = time.perf_counter() - t0
    total = len(mutants)
    effective = counts["killed"] + counts["timeout"] + counts["survived"]
    score = (
        100.0 * (counts["killed"] + counts["timeout"]) / effective
        if effective > 0
        else 100.0
    )

    survivors.sort(key=lambda m: m.mutant_id)
    if survivors:
        print("=== SURVIVED MUTANTS ===")
        for m in survivors:
            print(
                f"[{m.mutant_id:03d}] {TARGET_FILE}:{m.lineno} ({m.section}/{m.func_name}) {m.desc}"
            )
    if unviables:
        print("=== UNVIABLE MUTANTS ===")
        for m, det in unviables:
            print(
                f"[{m.mutant_id:03d}] {TARGET_FILE}:{m.lineno} ({m.section}/{m.func_name}) {m.desc} -> {det}"
            )

    print(
        f"SUMMARY total={total} killed={counts['killed']} timeout={counts['timeout']} "
        f"survived={counts['survived']} unviable={counts['unviable']} ignored={counts['ignored']} "
        f"score={score:.2f}% elapsed={elapsed:.2f}s"
    )
    return 0 if counts["survived"] == 0 and counts["unviable"] == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
