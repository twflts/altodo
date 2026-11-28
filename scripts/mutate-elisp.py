#!/usr/bin/env python3
"""Mutation testing runner for pure logic functions in altodo.el.

Intended to be executed inside ~/.gemini/config/rules/bin/mutation_sandbox.py
so the original workspace is never modified.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, asdict
from pathlib import Path

TARGET_FUNCTIONS = [
    "altodo--tag-end-ok-p",
    "altodo--string-tag-end-ok-p",
    "altodo--mask-inline-code",
    "altodo--has-matching-comment-fence-close-p",
    "altodo--parse-priority-condition",
    "altodo--date-matches-condition-p",
    "altodo--parse-date-condition",
    "altodo--expr-quoted-has-op-after-p",
    "altodo--expr-pattern-p",
    "altodo--tokenize-expr",
    "altodo--parse-expr-or",
    "altodo--parse-expr-and",
    "altodo--parse-expr-not",
    "altodo--parse-expr-primary",
    "altodo--parse-expr-pattern",
    "altodo--normalize-pattern",
    "altodo--validate-pattern",
    "altodo--normalize-heading-path",
    "altodo--find-heading-prefix-match",
    "altodo--done-tag-time",
    "altodo--wiki-link-search-types",
    "altodo--resolve-wiki-link-path",
]

TEST_FILES = [
    "test/spec-q1-q8-test.el",
    "test/sync-common-spec-test.el",
    "test/wiki-link-test.el",
    "test/dsl-compiler-test.el",
    "test/dsl-review-test.el",
    "test/dsl-date-compile-test.el",
    "test/done-file-test.el",
    "test/move-after-days-test.el",
    "test/due-date-filter-test.el",
    "test/start-date-filter-test.el",
]

# Ordered replacement rules applied only to code lines (not comments/docstrings).
MUTATION_RULES: list[tuple[str, str, str]] = [
    ("cmp_ge_to_gt", r"(?<!\S)\(>=\s", "(> "),
    ("cmp_le_to_lt", r"(?<!\S)\(<=\s", "(< "),
    ("cmp_gt_to_ge", r"(?<!\S)\(>\s", "(>= "),
    ("cmp_lt_to_le", r"(?<!\S)\(<\s", "(<= "),
    ("cmp_eq_to_ne", r"(?<!\S)\(=\s", "(/= "),
    ("cmp_ne_to_eq", r"(?<!\S)\(/=\s", "(= "),
    ("str_gt_to_lt", r"\(string>\s", "(string< "),
    ("when_to_unless", r"\(when\s", "(unless "),
    ("unless_to_when", r"\(unless\s", "(when "),
    ("not_remove", r"\(not\s+\(", "(identity ("),
]


@dataclass(frozen=True)
class Mutant:
    mutant_id: int
    func: str
    line_no: int
    rule: str
    original: str
    mutated: str


def find_defun_spans(lines: list[str], target_funcs: set[str]) -> list[tuple[str, int, int]]:
    """Find (func_name, start_idx, end_idx) spans in altodo.el."""
    spans: list[tuple[str, int, int]] = []
    i = 0
    n = len(lines)
    while i < n:
        m = re.match(r"^\(defun\s+([^\s(]+)", lines[i])
        if m and m.group(1) in target_funcs:
            name = m.group(1)
            start = i
            depth = 0
            in_str = False
            j = i
            while j < n:
                line = lines[j]
                k = 0
                in_comment = False
                while k < len(line):
                    ch = line[k]
                    if in_comment:
                        break
                    if in_str:
                        if ch == "\\":
                            k += 2
                            continue
                        if ch == '"':
                            in_str = False
                    else:
                        if ch == ";":
                            in_comment = True
                            break
                        if ch == "?":
                            if k + 1 < len(line) and line[k + 1] == "\\":
                                k += 3
                            else:
                                k += 2
                            continue
                        if ch == '"':
                            in_str = True
                        elif ch == "(":
                            depth += 1
                        elif ch == ")":
                            depth -= 1
                    k += 1
                j += 1
                if depth <= 0 and not in_str:
                    break
            spans.append((name, start, j))
            i = j
        else:
            i += 1
    return spans


def is_docstring_lines(lines: list[str], start: int, end: int) -> set[int]:
    """Return line indices belonging to the docstring of a defun."""
    doc_lines: set[int] = set()
    idx = start + 1
    while idx < end and not lines[idx].strip():
        idx += 1
    if idx < end and lines[idx].lstrip().startswith('"'):
        in_str = False
        while idx < end:
            doc_lines.add(idx)
            line = lines[idx]
            k = 0
            while k < len(line):
                ch = line[k]
                if in_str:
                    if ch == "\\":
                        k += 2
                        continue
                    if ch == '"':
                        in_str = False
                        return doc_lines
                else:
                    if ch == '"':
                        in_str = True
                k += 1
            idx += 1
    return doc_lines


def generate_mutants(lines: list[str], target_funcs: list[str]) -> list[Mutant]:
    """Generate targeted mutants within the specified defun spans."""
    spans = find_defun_spans(lines, set(target_funcs))
    mutants: list[Mutant] = []
    mid = 1
    for func, start, end in spans:
        doc_lines = is_docstring_lines(lines, start, end)
        for idx in range(start + 1, end):
            if idx in doc_lines:
                continue
            line = lines[idx]
            stripped = line.lstrip()
            if not stripped or stripped.startswith(";"):
                continue
            # Split off trailing comment naively only when no quotes precede ';'.
            code_part = line
            comment_part = ""
            if ";" in line and '"' not in line:
                semi = line.index(";")
                code_part, comment_part = line[:semi], line[semi:]
            # Avoid mutating inside string literals on lines containing quotes if match is inside quotes.
            for rule_name, pattern, repl in MUTATION_RULES:
                for m in re.finditer(pattern, code_part):
                    # Check if match start is inside a double-quoted string.
                    prefix = code_part[: m.start()]
                    quote_count = len(re.findall(r'(?<!\\)"', prefix))
                    if quote_count % 2 == 1:
                        continue
                    mutated_code = (
                        code_part[: m.start()] + repl + code_part[m.end() :]
                    )
                    mutated_line = mutated_code + comment_part
                    if mutated_line != line:
                        mutants.append(
                            Mutant(
                                mutant_id=mid,
                                func=func,
                                line_no=idx + 1,
                                rule=rule_name,
                                original=line.rstrip("\n"),
                                mutated=mutated_line.rstrip("\n"),
                            )
                        )
                        mid += 1
    return mutants


def run_emacs_tests(load_dir: Path, project_root: Path, emacs_cmd: str, timeout_sec: int) -> tuple[str, str]:
    """Run targeted ERT test files with LOAD_DIR shadowing altodo.el."""
    cmd = [emacs_cmd, "--batch", "-L", str(load_dir), "-L", str(project_root), "-l", "ert"]
    for tf in TEST_FILES:
        cmd.extend(["-l", str(project_root / tf)])
    cmd.extend(["-f", "ert-run-tests-batch-and-exit"])
    try:
        proc = subprocess.run(
            cmd,
            cwd=str(project_root),
            capture_output=True,
            text=True,
            timeout=timeout_sec,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return "timeout", "timeout"
    combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
    if proc.returncode == 0:
        return "survived", ""
    if "End of file during parsing" in combined or "Invalid read syntax" in combined:
        return "unviable", combined[-400:]
    return "killed", ""


def evaluate_mutant(
    mutant: Mutant,
    base_lines: list[str],
    project_root: Path,
    emacs_cmd: str,
    timeout_sec: int,
) -> dict[str, object]:
    """Write a single mutated copy of altodo.el into a temp dir and test it."""
    with tempfile.TemporaryDirectory(prefix="altodo-mut-") as tmp:
        tmp_path = Path(tmp)
        mutated_lines = list(base_lines)
        mutated_lines[mutant.line_no - 1] = mutant.mutated + "\n"
        (tmp_path / "altodo.el").write_text("".join(mutated_lines), encoding="utf-8")
        status, detail = run_emacs_tests(tmp_path, project_root, emacs_cmd, timeout_sec)
        result = asdict(mutant)
        result["status"] = status
        if detail:
            result["detail"] = detail
        return result


def main() -> int:
    parser = argparse.ArgumentParser(description="Run mutation tests for altodo.el")
    parser.add_argument("--project", default=".", help="Project root directory")
    parser.add_argument("--emacs", default=os.environ.get("EMACS", "emacs"))
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--timeout", type=int, default=15)
    parser.add_argument("--list", action="store_true", help="List mutants and exit")
    parser.add_argument("--report", default="mutation-elisp-report.json")
    args = parser.parse_args()

    project_root = Path(args.project).resolve()
    source_file = project_root / "altodo.el"
    base_lines = source_file.read_text(encoding="utf-8").splitlines(keepends=True)

    mutants = generate_mutants(base_lines, TARGET_FUNCTIONS)
    if args.list:
        for m in mutants:
            print(f"#{m.mutant_id} {m.func}:{m.line_no} [{m.rule}] {m.original.strip()} => {m.mutated.strip()}")
        print(f"TOTAL_MUTANTS={len(mutants)}")
        return 0

    if not mutants:
        print("ERROR: 0 mutants generated", file=sys.stderr)
        return 1

    # Baseline check without mutation.
    t0 = time.monotonic()
    with tempfile.TemporaryDirectory(prefix="altodo-base-") as tmp:
        tmp_path = Path(tmp)
        (tmp_path / "altodo.el").write_text("".join(base_lines), encoding="utf-8")
        base_status, base_detail = run_emacs_tests(tmp_path, project_root, args.emacs, args.timeout)
        if base_status != "survived":
            print(f"ERROR: baseline tests failed ({base_status}): {base_detail}", file=sys.stderr)
            return 1

    results: list[dict[str, object]] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        futs = [
            pool.submit(evaluate_mutant, m, base_lines, project_root, args.emacs, args.timeout)
            for m in mutants
        ]
        for fut in concurrent.futures.as_completed(futs):
            results.append(fut.result())

    results.sort(key=lambda r: int(r["mutant_id"]))
    elapsed = time.monotonic() - t0

    counts = {"killed": 0, "timeout": 0, "survived": 0, "unviable": 0, "ignored": 0}
    for r in results:
        counts[str(r["status"])] += 1

    denom = counts["killed"] + counts["timeout"] + counts["survived"]
    score = (counts["killed"] + counts["timeout"]) / denom * 100.0 if denom > 0 else 0.0

    report = {
        "target": "altodo.el",
        "functions": TARGET_FUNCTIONS,
        "test_files": TEST_FILES,
        "elapsed_sec": round(elapsed, 2),
        "counts": counts,
        "score_percent": round(score, 2),
        "survivors": [r for r in results if r["status"] == "survived"],
        "unviable": [r for r in results if r["status"] == "unviable"],
    }
    Path(args.report).write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")

    print(
        f"MUTATION_SUMMARY total={len(mutants)} killed={counts['killed']} "
        f"timeout={counts['timeout']} survived={counts['survived']} "
        f"unviable={counts['unviable']} ignored={counts['ignored']} "
        f"score={score:.2f}% elapsed={elapsed:.2f}s"
    )
    for s in report["survivors"]:
        print(f"SURVIVED #{s['mutant_id']} {s['func']}:{s['line_no']} [{s['rule']}]")
        print(f"  - {s['original']}")
        print(f"  + {s['mutated']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
