#!/usr/bin/env python3
# altodo.py — Version 0.1.0 | License: MIT | Copyright (c) 2026 twofaults
"""altodo Python CLI（単一ファイル配布版・標準ライブラリのみ）。

`.altodo` ファイルから完了 (`[x]`)・廃止 (`[~]`) タスクを done ファイルへ
一括移動する `move-done` と、altodo.el 互換 DSL・拡張 DSL・簡易オプションで
絞り込んだ行を標準出力へ出力する `filter` を提供する。

動作環境: Python 3.10 以上（外部依存なし）。ライセンス: MIT。

アーキテクチャ構成（依存方向は上 → 下の単方向のみ）:
    Section 1: Constants & Enums          共通定数・列挙型（値の正本）
    Section 2: Exception Hierarchy        独自例外と終了コード定義
    Section 3: Parser & Inline Extractors 1 パス O(N) 構文解析・インライン抽出
    Section 4: DSL Compiler & Context     DSL コンパイラ・条件合成・表示コンテキスト
    Section 5: Mover & Atomic File I/O    終了タスク抽出・O(N+E) 階層挿入・原子的更新
    Section 6: CLI Entrypoint             argparse・サブコマンド実行・main()
"""

from __future__ import annotations

import argparse
import calendar
import json
import math
import os
import re
import stat
import sys
import tempfile
from dataclasses import dataclass
from datetime import date, datetime
from enum import Enum, IntEnum
from typing import Callable, Collection, NoReturn, Sequence

__all__ = [
    # Metadata
    "__version__",
    "__license__",
    # Section 1: Constants & Enums
    "TaskState",
    "MoveUnit",
    "DisplayContext",
    "MultilineMode",
    "CombineMode",
    "ExitCode",
    "LintIssue",
    "LintRules",
    "SkipStats",
    "INDENT_SIZE",
    "COMMENT_MARKER",
    "FLAG_STAR",
    "FLAG_PRIORITY",
    "MAX_PRIORITY_LEVEL",
    "DEFAULT_DONE_SUFFIX",
    "DEFAULT_DATE_FORMAT",
    "DEFAULT_WEEK_START",
    "EXPR_MAX_DEPTH",
    "STATE_NAME_TO_STATE",
    "STATE_CHAR_TO_STATE",
    "STATE_BRACKET_TO_STATE",
    "FINISHED_STATES",
    "SIMPLE_PATTERNS",
    "ARG_PATTERNS",
    "SPACE_ARG_PATTERNS",
    "LEGACY_LOGIC_OPS",
    "VALID_FLAG_NAMES",
    "LINT_CODES",
    # Section 2: Exception Hierarchy
    "AltodoError",
    "CliUsageError",
    "DslSyntaxError",
    "MovePreconditionError",
    "FileOperationError",
    "PartialMoveError",
    # Section 3: Parser & Inline Extractors
    "LineKind",
    "HeadingInfo",
    "LineInfo",
    "ParsedDocument",
    "is_strict_int",
    "validate_date_format",
    "compile_date_format_regex",
    "parse_date_with_format",
    "decode_altodo_bytes",
    "split_altodo_text",
    "read_altodo_file",
    "mask_inline_code",
    "parse_flags",
    "extract_tags",
    "extract_done_tag_value",
    "extract_persons",
    "extract_dates",
    "resolve_done_date",
    "parse_document",
    # Section 4: DSL Compiler & Context
    "LinePredicate",
    "FilterConfig",
    "split_legacy_logic_args",
    "is_expression_syntax",
    "compile_single_pattern",
    "compile_dsl",
    "parse_state_option",
    "combine_predicates",
    "parse_today_option",
    "validate_week_start",
    "match_document_lines",
    "compute_display_lines",
    "count_matches",
    "validate_count_by",
    "count_by_group",
    "format_output_lines",
    # Section 5: Mover & Atomic File I/O
    "MovableEntry",
    "MovePlan",
    "validate_done_suffix",
    "validate_after_days",
    "resolve_default_done_path",
    "validate_move_preconditions",
    "extract_movable_entries",
    "build_updated_source_lines",
    "build_updated_done_lines",
    "serialize_lines",
    "atomic_write_bytes",
    "plan_move_done",
    "execute_move_done",
    # Section 6: Lint & CLI Entrypoint
    "validate_lint_ignore_codes",
    "validate_lint_rules",
    "lint_document",
    "lint_documents",
    "main",
]


# ============================================================================
# Section 1: Constants & Enums
# 共通定数・列挙型（フォーマット規則および既定値の正本）。
# ============================================================================


__version__: str = "0.1.0"
__license__: str = "MIT"


class TaskState(str, Enum):
    """タスク行の 5 種類の状態文字（小文字のみ）。"""

    OPEN = " "
    PROGRESS = "@"
    WAITING = "w"
    DONE = "x"
    CANCELLED = "~"


class MoveUnit(str, Enum):
    """move-done の移動単位。"""

    SUBTREE = "subtree"
    LINE = "line"


class DisplayContext(str, Enum):
    """filter の表示コンテキスト。"""

    HEADING_ONLY = "heading-only"
    PARENTS = "parents"
    ALL = "all"
    NONE = "none"


@dataclass(frozen=True, slots=True)
class LintIssue:
    """lint サブコマンドが検出した 1 件の問題。"""

    line_no: int
    code: str
    message: str


@dataclass(frozen=True, slots=True)
class LintRules:
    """lint の任意プロジェクト規約オプション（None は無効）。"""

    max_depth: int | None = None
    max_line_length: int | None = None
    max_roots_per_heading: int | None = None
    require_id: str | None = None
    id_pattern: str | None = None


@dataclass(frozen=True, slots=True)
class SkipStats:
    """move-done で移動されなかった終了タスクの理由別件数。"""

    missing_done: int = 0
    too_recent: int = 0
    open_children: int = 0

    @property
    def total(self) -> int:
        return self.missing_done + self.too_recent + self.open_children


class MultilineMode(str, Enum):
    """filter の複数行コメント表示制御。"""

    AUTO = "auto"
    SHOW = "show"
    HIDE = "hide"


class CombineMode(str, Enum):
    """filter の複数条件結合モード。"""

    AND = "and"
    OR = "or"


class ExitCode(IntEnum):
    """CLI の終了コード。"""

    OK = 0
    RUNTIME_ERROR = 1
    USAGE_ERROR = 2
    PARTIAL_FAILURE = 3


INDENT_SIZE: int = 4
COMMENT_MARKER: str = "///"
FLAG_STAR: str = "+"
FLAG_PRIORITY: str = "!"
MAX_PRIORITY_LEVEL: int = 3

DEFAULT_DONE_SUFFIX: str = "_done"
DEFAULT_DATE_FORMAT: str = "%Y-%m-%d"
DEFAULT_WEEK_START: int = 0
EXPR_MAX_DEPTH: int = 64

STATE_NAME_TO_STATE: dict[str, TaskState] = {
    "open": TaskState.OPEN,
    "progress": TaskState.PROGRESS,
    "waiting": TaskState.WAITING,
    "done": TaskState.DONE,
    "cancelled": TaskState.CANCELLED,
}

STATE_CHAR_TO_STATE: dict[str, TaskState] = {
    state.value: state for state in TaskState
}

STATE_BRACKET_TO_STATE: dict[str, TaskState] = {
    f"[{state.value}]": state for state in TaskState
}

FINISHED_STATES: frozenset[TaskState] = frozenset(
    {TaskState.DONE, TaskState.CANCELLED}
)

SIMPLE_PATTERNS: frozenset[str] = frozenset(
    {
        "done",
        "progress",
        "waiting",
        "open",
        "cancelled",
        "priority",
        "star",
        "has-multiline-comment",
        "task",
        "comment",
        "multiline-comment",
        "heading",
        "empty-line",
        "any-line",
    }
)

ARG_PATTERNS: frozenset[str] = frozenset(
    {
        "tag",
        "person",
        "priority",
        "text",
        "regexp",
        "level",
        "heading",
        "due-date",
        "start-date",
        "done-date",
        "tag-value",
        "state-any",
        "has-any-flag",
        "has-any-tag",
        "has-all-tags",
        "has-any-person",
        "parent-task-regexp",
        "root-task-regexp",
        "multiline-comment-contains",
    }
)

SPACE_ARG_PATTERNS: frozenset[str] = frozenset(
    {
        "text",
        "regexp",
        "heading",
        "tag-value",
        "parent-task-regexp",
        "root-task-regexp",
        "multiline-comment-contains",
    }
)

LEGACY_LOGIC_OPS: frozenset[str] = frozenset({"and", "or", "not"})

VALID_FLAG_NAMES: frozenset[str] = frozenset({"star", "priority"})

LINT_CODES: frozenset[str] = frozenset(
    {
        "done-missing-timestamp",
        "cancelled-missing-timestamp",
        "open-with-done-tag",
        "duplicate-id",
        "dangling-dep",
        "invalid-indent",
        "invalid-task-syntax",
        "unclosed-comment-fence",
        "unclosed-code-fence",
        "empty-id",
        "circular-dep",
        "empty-seq-tasks",
        "invalid-date",
        "duplicate-done-tag",
        "max-depth-exceeded",
        "line-too-long",
        "too-many-roots-per-heading",
        "missing-id",
        "invalid-id-format",
    }
)


# ============================================================================
# Section 2: Exception Hierarchy
# 終了コードと対応する独自例外階層（AltodoError 基底）。
# ============================================================================


class AltodoError(Exception):
    """altodo CLI の基底例外。"""

    exit_code: int = int(ExitCode.RUNTIME_ERROR)

    def __init__(self, message: str, *, hint: str | None = None) -> None:
        super().__init__(message)
        self.message = message
        self.hint = hint


class CliUsageError(AltodoError):
    """引数・オプション指定の誤り（終了コード 2）。"""

    exit_code: int = int(ExitCode.USAGE_ERROR)


class DslSyntaxError(AltodoError):
    """DSL パターン・正規表現・日付条件の構文誤り（終了コード 2）。"""

    exit_code: int = int(ExitCode.USAGE_ERROR)


class MovePreconditionError(AltodoError):
    """move-done の事前検証違反（終了コード 1）。"""

    exit_code: int = int(ExitCode.RUNTIME_ERROR)


class FileOperationError(AltodoError):
    """ファイル読み込み・書き込み・デコード失敗（終了コード 1）。"""

    exit_code: int = int(ExitCode.RUNTIME_ERROR)


class PartialMoveError(FileOperationError):
    """done ファイル更新成功後に元ファイル更新が失敗した状態（終了コード 3）。"""

    exit_code: int = int(ExitCode.PARTIAL_FAILURE)

    def __init__(
        self,
        message: str,
        *,
        hint: str | None = None,
        source_path: str | None = None,
        done_path: str | None = None,
    ) -> None:
        super().__init__(message, hint=hint)
        self.source_path = source_path
        self.done_path = done_path


# ============================================================================
# Section 3: Parser & Inline Extractors
# UTF-8/NUL 検証、インライン抽出、1 パス O(N) 文書解析。
# ============================================================================


class LineKind(str, Enum):
    """解析後の行種別。"""

    TASK = "task"
    COMMENT = "comment"
    MULTILINE_COMMENT = "multiline-comment"
    HEADING = "heading"
    SETEXT_UNDERLINE = "setext-underline"
    EMPTY = "empty"
    CODE_BLOCK = "code-block"
    OTHER = "other"


@dataclass(frozen=True)
class HeadingInfo:
    """トップレベル見出しの構造と範囲（行インデックスはすべて 0 始まり）。"""

    index: int
    line_idx: int
    underline_idx: int | None
    level: int
    text: str
    is_setext: bool
    content_start: int
    section_end: int
    direct_end: int
    path: tuple[tuple[int, str], ...]


@dataclass(slots=True)
class LineInfo:
    """1 行分の解析結果。"""

    line_idx: int
    raw: str
    kind: LineKind
    indent: int
    state: TaskState | None = None
    body: str = ""
    has_star: bool = False
    priority: int = 0
    heading_idx: int | None = None
    enclosing_headings: tuple[int, ...] = ()
    parent_task_idx: int | None = None
    root_task_idx: int | None = None
    multiline_comment_range: tuple[int, int] | None = None
    in_comment_fence: bool = False


@dataclass
class ParsedDocument:
    """文書全体の解析結果。"""

    lines: list[LineInfo]
    headings: list[HeadingInfo]
    newline: str = "\n"
    has_trailing_newline: bool = True
    date_format: str = DEFAULT_DATE_FORMAT
    has_bom: bool = False
    unclosed_top_fence_idx: int | None = None
    unclosed_comment_fences: tuple[int, ...] = ()
    front_matter_lines: int = 0

    def __post_init__(self) -> None:
        self._masked_raw_cache: dict[int, str] = {}
        self._masked_body_cache: dict[int, str] = {}
        self._tags_cache: dict[int, list[tuple[str, str | None]]] = {}
        self._persons_cache: dict[int, list[str]] = {}
        self._dates_cache: dict[int, tuple[date | None, date | None]] = {}
        self._done_date_cache: dict[int, date | None] = {}

    def _masked_raw(self, line_idx: int) -> str:
        cached = self._masked_raw_cache.get(line_idx)
        if cached is not None:
            return cached
        masked = mask_inline_code(self.lines[line_idx].raw)
        self._masked_raw_cache[line_idx] = masked
        return masked

    def _masked_body(self, line_idx: int) -> str:
        cached = self._masked_body_cache.get(line_idx)
        if cached is not None:
            return cached
        masked = mask_inline_code(self.lines[line_idx].body)
        self._masked_body_cache[line_idx] = masked
        return masked

    def line_tags(self, line_idx: int) -> list[tuple[str, str | None]]:
        """指定行のタグ一覧を返す（タスク行・/// 行のみ対象）。"""
        cached = self._tags_cache.get(line_idx)
        if cached is not None:
            return cached
        info = self.lines[line_idx]
        if info.kind in (LineKind.TASK, LineKind.COMMENT) and "#" in info.raw:
            result = _extract_tags_from_masked(self._masked_raw(line_idx))
        else:
            result = []
        self._tags_cache[line_idx] = result
        return result

    def line_persons(self, line_idx: int) -> list[str]:
        """指定行の担当者一覧を返す（タスク行・/// 行の本文のみ対象）。"""
        cached = self._persons_cache.get(line_idx)
        if cached is not None:
            return cached
        info = self.lines[line_idx]
        if info.kind in (LineKind.TASK, LineKind.COMMENT) and "@" in info.body:
            result = [
                match.group(1)
                for match in _PERSON_RE.finditer(self._masked_body(line_idx))
            ]
        else:
            result = []
        self._persons_cache[line_idx] = result
        return result

    def line_dates(self, line_idx: int) -> tuple[date | None, date | None]:
        """指定行の (開始日, 期日) を返す（タスク行・/// 行のみ対象）。"""
        cached = self._dates_cache.get(line_idx)
        if cached is not None:
            return cached
        info = self.lines[line_idx]
        if info.kind in (LineKind.TASK, LineKind.COMMENT) and "->" in info.raw:
            result = _extract_dates_from_masked(
                self._masked_raw(line_idx), self.date_format
            )
        else:
            result = (None, None)
        self._dates_cache[line_idx] = result
        return result

    def line_done_date(self, line_idx: int) -> date | None:
        """指定行の #done 解決済みローカル暦日を返す（タスク行・/// 行のみ対象）。"""
        if line_idx in self._done_date_cache:
            return self._done_date_cache[line_idx]
        value = extract_done_tag_value(self.line_tags(line_idx))
        result = (
            resolve_done_date(value, self.date_format)
            if value is not None
            else None
        )
        self._done_date_cache[line_idx] = result
        return result

    def heading_path_for_line(self, line_idx: int) -> tuple[tuple[int, str], ...]:
        """指定行を包含する見出し階層パス [(level, text), ...] を返す。"""
        enclosing = self.lines[line_idx].enclosing_headings
        if not enclosing:
            return ()
        return self.headings[enclosing[-1]].path


# 厳密な行種別正規表現（doc/altodo_spec_compact.md 準拠）
_TASK_LINE_RE = re.compile(r"^([ ]*)\[([x@w~ ])\](?: (.*)|)$")
_COMMENT_LINE_RE = re.compile(r"^([ ]*)/// (.*)$")
_ATX_HEADING_RE = re.compile(r"^[ ]{0,3}(#{1,6})[ \t]+(.+?)(?:[ \t]+#+[ \t]*)?$")
_SETEXT_UNDERLINE_RE = re.compile(r"^[ ]{0,3}(=+|-+)[ \t]*$")
_EMPTY_LINE_RE = re.compile(r"^[ \t]*$")
_FENCE_BODY_OPEN_RE = re.compile(r"^(`{3,}|~{3,})(.*)$")
_YAML_FM_OPEN_RE = re.compile(r"^---[ \t]*$")
_YAML_FM_CLOSE_RE = re.compile(r"^(?:---|\.\.\.)[ \t]*$")
_PRIORITY_PREFIX_RE = re.compile(r"(!+) ")

# インライン抽出正規表現
_TAG_RE = re.compile(
    r'(?<![^ \t])#([a-zA-Z0-9_-]+)(?::(?:"([^"]*)"|([^" \t][^ \t]*)))?(?=$|[ \t])'
)
_PERSON_RE = re.compile(r"(?<![^ \t])@([^ \t\[\]][^ \t]*)(?=$|[ \t])")

# #done タイムスタンプ解析用
_ISO_OFFSET_RE = re.compile(
    r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}(?::\d{2})?)(?:\.(\d+))?"
    r"(Z|[+-]\d{2}(?::?\d{2})?)$"
)
_ISO_NAIVE_RE = re.compile(
    r"^(\d{4})-(\d{2})-(\d{2})(?:$|[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?$)"
)
_UNIX_TS_RE = re.compile(r"^\d{9,}$")
_UNSUPPORTED_PCT_RE = re.compile(r"%(?![Ymd%])")

_DATE_FORMAT_CACHE: dict[str, tuple[re.Pattern[str], list[str], str]] = {}
_DATE_EXTRACT_CACHE: dict[
    str, tuple[re.Pattern[str], re.Pattern[str], list[str]]
] = {}


def is_strict_int(value: object) -> bool:
    """bool を除外して int かどうか判定する。"""
    return isinstance(value, int) and not isinstance(value, bool)


def validate_date_format(fmt: str) -> None:
    """日付書式に %Y・%m・%d が各 1 回含まれ、未対応の % 指定子がないことを検証する。"""
    if not isinstance(fmt, str) or not fmt:
        raise CliUsageError("日付書式が空です。")
    cleaned = fmt.replace("%%", "")
    if _UNSUPPORTED_PCT_RE.search(cleaned):
        raise CliUsageError(
            f"日付書式 '{fmt}' に未対応の書式指定子が含まれています（使用可能: %Y・%m・%d・%%）。"
        )
    counts = {
        spec: cleaned.count(spec) for spec in ("%Y", "%m", "%d")
    }
    missing = [spec for spec, cnt in counts.items() if cnt == 0]
    duplicated = [spec for spec, cnt in counts.items() if cnt > 1]
    if missing or duplicated:
        raise CliUsageError(
            f"日付書式 '{fmt}' には %Y・%m・%d を各 1 回ずつ含めてください。"
        )


def compile_date_format_regex(
    fmt: str,
) -> tuple[re.Pattern[str], list[str], str]:
    """日付書式から厳密マッチ正規表現・フィールド出現順・部分パターン文字列を生成する。"""
    cached = _DATE_FORMAT_CACHE.get(fmt)
    if cached is not None:
        return cached
    validate_date_format(fmt)
    parts: list[str] = []
    order: list[str] = []
    i = 0
    n = len(fmt)
    while i < n:
        if fmt[i] == "%" and i + 1 < n:
            code = fmt[i + 1]
            if code == "Y":
                parts.append(r"(\d{4})")
                order.append("Y")
                i += 2
                continue
            if code == "m":
                parts.append(r"(\d{2})")
                order.append("m")
                i += 2
                continue
            if code == "d":
                parts.append(r"(\d{2})")
                order.append("d")
                i += 2
                continue
            if code == "%":
                parts.append("%")
                i += 2
                continue
        parts.append(re.escape(fmt[i]))
        i += 1
    pattern_str = "".join(parts)
    compiled = re.compile(f"^{pattern_str}$")
    result = (compiled, order, pattern_str)
    _DATE_FORMAT_CACHE[fmt] = result
    return result


def _groups_to_date(groups: tuple[str, ...], order: list[str]) -> date | None:
    """正規表現グループとフィールド順から実在する date を生成する。"""
    mapping = dict(zip(order, groups))
    try:
        return date(int(mapping["Y"]), int(mapping["m"]), int(mapping["d"]))
    except ValueError:
        return None


def parse_date_with_format(
    date_str: str, fmt: str = DEFAULT_DATE_FORMAT
) -> date | None:
    """指定書式で日付文字列を解析し、実在する暦日なら date を返す。"""
    compiled, order, _ = compile_date_format_regex(fmt)
    match = compiled.match(date_str)
    if not match:
        return None
    return _groups_to_date(match.groups(), order)


def decode_altodo_bytes(
    raw: bytes, source_label: str
) -> tuple[list[str], str, bool]:
    """UTF-8 バイト列を検証・デコードし (行リスト, 改行コード, 末尾改行有無) を返す（UTF-8 BOM 自動除去）。"""
    if raw.startswith(b"\xef\xbb\xbf"):
        raw = raw[3:]
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise FileOperationError(
            f"{source_label}: UTF-8 としてデコードできません ({exc.reason})。"
        ) from exc
    return split_altodo_text(text, source_label)


def split_altodo_text(
    text: str, source_label: str = "<input>"
) -> tuple[list[str], str, bool]:
    """テキストの NUL チェックおよび LF/CRLF のみによる行分割を行う（先頭 BOM 自動除去）。"""
    if "\x00" in text:
        raise FileOperationError(
            f"{source_label}: NUL 文字 (\\x00) を含むため処理できません。"
        )
    if text.startswith("\ufeff"):
        text = text[1:]
    if not text:
        return [], "\n", False

    nl_pos = text.find("\n")
    if nl_pos > 0 and text[nl_pos - 1] == "\r":
        newline = "\r\n"
    else:
        newline = "\n"

    has_trailing_newline = text.endswith("\n")
    raw_lines = text.split("\n")
    if has_trailing_newline:
        raw_lines.pop()
    lines = [
        line[:-1] if line.endswith("\r") else line for line in raw_lines
    ]
    return lines, newline, has_trailing_newline


def _read_altodo_file_with_bom(path: str) -> tuple[list[str], str, bool, bool]:
    """ファイルを読み込み (行リスト, 改行コード, 末尾改行有無, BOM 有無) を返す。"""
    try:
        with open(path, "rb") as fp:
            raw = fp.read()
    except OSError as exc:
        raise FileOperationError(
            f"{path}: ファイルを読み込めません ({exc.strerror or exc})。"
        ) from exc
    has_bom = raw.startswith(b"\xef\xbb\xbf")
    lines, newline, has_trailing = decode_altodo_bytes(raw, path)
    return lines, newline, has_trailing, has_bom


def read_altodo_file(path: str) -> tuple[list[str], str, bool]:
    """ファイルをバイナリ読み込みして UTF-8 / NUL 検証付きで行リストへ変換する。"""
    lines, newline, has_trailing, _ = _read_altodo_file_with_bom(path)
    return lines, newline, has_trailing


def mask_inline_code(line: str) -> str:
    """単一行内の CommonMark インラインコード範囲を O(L) で同数の半角スペースへ置換する。"""
    if "`" not in line:
        return line

    # パス 1: 全バッククォート列を収集し、長さ別に位置を索引化する
    # 直前に奇数個の '\' があるバッククォートは開き記号にしない（CommonMark 準拠）
    n = len(line)
    runs: list[tuple[int, int, int, bool]] = []  # (start, end, length, can_open)
    by_len: dict[int, list[int]] = {}
    i = 0
    while i < n:
        if line[i] != "`":
            i += 1
            continue
        bs = 0
        k = i - 1
        while k >= 0 and line[k] == "\\":
            bs += 1
            k -= 1
        start = i
        while i < n and line[i] == "`":
            i += 1
        tick_len = i - start
        if bs % 2 == 1:
            # 先頭 1 文字のみエスケープ扱い（閉じ記号候補として 1 連を登録し、残りがあれば開き可能）
            run_idx = len(runs)
            runs.append((start, start + 1, 1, False))
            by_len.setdefault(1, []).append(run_idx)
            if tick_len > 1:
                run_idx2 = len(runs)
                runs.append((start + 1, i, tick_len - 1, True))
                by_len.setdefault(tick_len - 1, []).append(run_idx2)
        else:
            run_idx = len(runs)
            runs.append((start, i, tick_len, True))
            by_len.setdefault(tick_len, []).append(run_idx)

    # パス 2: 長さ別の単調ポインタで O(L) マッチング
    chars = list(line)
    ptrs: dict[int, int] = {length: 0 for length in by_len}
    r_idx = 0
    num_runs = len(runs)
    while r_idx < num_runs:
        start, _end, tick_len, can_open = runs[r_idx]
        if not can_open:
            r_idx += 1
            continue
        positions = by_len[tick_len]
        p = ptrs[tick_len]
        pos_len = len(positions)
        while p < pos_len and positions[p] <= r_idx:
            p += 1
        ptrs[tick_len] = p
        if p < pos_len:
            close_run_idx = positions[p]
            close_end = runs[close_run_idx][1]
            for pos in range(start, close_end):
                chars[pos] = " "
            r_idx = close_run_idx + 1
        else:
            r_idx += 1
    return "".join(chars)


def parse_flags(rest: str) -> tuple[bool, int]:
    """タスク状態マーク直後または /// 直後の本文から (has_star, priority) を抽出する。"""
    has_star = False
    priority = 0
    pos = 0
    for _ in range(2):
        if not has_star and rest.startswith("+ ", pos):
            has_star = True
            pos += 2
        elif priority == 0:
            match = _PRIORITY_PREFIX_RE.match(rest, pos)
            if match:
                priority = min(len(match.group(1)), MAX_PRIORITY_LEVEL)
                pos = match.end()
            else:
                break
        else:
            break
    return has_star, priority


def _extract_tags_from_masked(masked: str) -> list[tuple[str, str | None]]:
    """マスク済み行文字列からタグ一覧を抽出する。"""
    tags: list[tuple[str, str | None]] = []
    for match in _TAG_RE.finditer(masked):
        name = match.group(1)
        quoted = match.group(2)
        unquoted = match.group(3)
        if quoted is not None:
            tags.append((name, quoted))
        elif unquoted is not None:
            tags.append((name, unquoted))
        else:
            tags.append((name, None))
    return tags


def extract_tags(line: str) -> list[tuple[str, str | None]]:
    """行（インラインコード外）から (name, value_or_none) のタグ一覧を抽出する。"""
    if "#" not in line:
        return []
    return _extract_tags_from_masked(mask_inline_code(line))


def extract_done_tag_value(
    tags: list[tuple[str, str | None]],
) -> str | None:
    """タグ一覧から最初の値付き #done タグの値を返す（大文字小文字区別なし）。"""
    for name, value in tags:
        if name.lower() == "done" and value is not None:
            return value
    return None


def extract_persons(body: str) -> list[str]:
    """本文（インラインコード外）から @person 名一覧を抽出する。"""
    if "@" not in body:
        return []
    masked = mask_inline_code(body)
    return [match.group(1) for match in _PERSON_RE.finditer(masked)]


def _get_date_extract_regexes(
    fmt: str,
) -> tuple[re.Pattern[str], re.Pattern[str], list[str]]:
    """開始日・期日抽出用の正規表現を事前コンパイルしてキャッシュする。"""
    cached = _DATE_EXTRACT_CACHE.get(fmt)
    if cached is not None:
        return cached
    _, order, date_pat = compile_date_format_regex(fmt)
    start_re = re.compile(rf"(?:^|[ \t]){date_pat} ->(?=$|[ \t])")
    due_re = re.compile(rf"(?:^|[ \t])-> {date_pat}(?=$|[ \t])")
    result = (start_re, due_re, order)
    _DATE_EXTRACT_CACHE[fmt] = result
    return result


def _extract_dates_from_masked(
    masked: str, fmt: str
) -> tuple[date | None, date | None]:
    """マスク済み行文字列から (開始日, 期日) を抽出する。"""
    start_re, due_re, order = _get_date_extract_regexes(fmt)

    start_date: date | None = None
    for match in start_re.finditer(masked):
        parsed = _groups_to_date(match.groups(), order)
        if parsed is not None:
            start_date = parsed
            break

    due_date: date | None = None
    for match in due_re.finditer(masked):
        parsed = _groups_to_date(match.groups(), order)
        if parsed is not None:
            due_date = parsed
            break

    return start_date, due_date


def extract_dates(
    line: str, fmt: str = DEFAULT_DATE_FORMAT
) -> tuple[date | None, date | None]:
    """行（インラインコード外）から (開始日, 期日) を抽出する。"""
    if "->" not in line:
        return None, None
    return _extract_dates_from_masked(mask_inline_code(line), fmt)


def resolve_done_date(
    value: str, fmt: str = DEFAULT_DATE_FORMAT
) -> date | None:
    """#done タグ値をローカルタイムゾーンの暦日（date）へ解決する。"""
    if not value:
        return None

    # (1) オフセット付き ISO 8601 (Z / ±HH:MM / ±HHMM / ±HH、任意桁数の小数秒対応)
    m_off = _ISO_OFFSET_RE.match(value)
    if m_off:
        date_part, time_part, frac_part, tz_part = m_off.groups()
        if frac_part is not None:
            # Python 3.10 互換のため小数秒を 6 桁（マイクロ秒）へ正規化する
            frac_norm = "." + frac_part[:6].ljust(6, "0")
        else:
            frac_norm = ""
        if tz_part == "Z":
            tz_norm = "+00:00"
        elif len(tz_part) == 3:
            tz_norm = f"{tz_part}:00"
        elif ":" not in tz_part:
            tz_norm = f"{tz_part[:3]}:{tz_part[3:]}"
        else:
            tz_norm = tz_part
        try:
            dt = datetime.fromisoformat(
                f"{date_part}T{time_part}{frac_norm}{tz_norm}"
            )
            return dt.astimezone().date()
        except (ValueError, OverflowError, OSError):
            return None

    # (2) オフセットなし ISO 8601 日付または日時
    m_naive = _ISO_NAIVE_RE.match(value)
    if m_naive:
        y, mo, d = int(m_naive.group(1)), int(m_naive.group(2)), int(m_naive.group(3))
        hh = m_naive.group(4)
        try:
            if hh is not None:
                mi = int(m_naive.group(5))
                sc = int(m_naive.group(6)) if m_naive.group(6) is not None else 0
                datetime(y, mo, d, int(hh), mi, sc)
            return date(y, mo, d)
        except ValueError:
            return None

    # (3) 9 桁以上の整数（Unix 時間・秒）
    if _UNIX_TS_RE.match(value):
        try:
            ts = int(value)
            return datetime.fromtimestamp(ts).astimezone().date()
        except (ValueError, OverflowError, OSError):
            return None

    # (4) --date-format フォールバック
    return parse_date_with_format(value, fmt)


def _leading_spaces(line: str) -> int:
    """行頭の半角スペース数を返す。"""
    count = 0
    for ch in line:
        if ch == " ":
            count += 1
        else:
            break
    return count


def _match_fence_open(text: str) -> tuple[str, int] | None:
    """フェンス開始行（インデント除去済みテキスト）なら (文字種, 長さ) を返す。"""
    match = _FENCE_BODY_OPEN_RE.match(text)
    if not match:
        return None
    marker, info = match.groups()
    char = marker[0]
    if char == "`" and "`" in info:
        return None
    return char, len(marker)


def _is_fence_close(text: str, fence_char: str, fence_len: int) -> bool:
    """インデント除去済みテキストが対応する終了フェンスか判定する。"""
    if not text.startswith(fence_char * fence_len):
        return False
    idx = 0
    n = len(text)
    while idx < n and text[idx] == fence_char:
        idx += 1
    return text[idx:].strip(" \t") == ""


def _is_top_fence_close(line: str, fence_char: str, fence_len: int) -> bool:
    """トップレベルの終了フェンス（0〜3 スペース + 同文字種・開始長以上 + 空白のみ）か判定する。"""
    lead = _leading_spaces(line)
    if lead > 3:
        return False
    return _is_fence_close(line[lead:], fence_char, fence_len)


def _detect_yaml_front_matter_lines(lines: list[str]) -> int:
    """文書先頭に YAML front matter（--- 〜 ---/...）がある場合、その行数（閉じ行の次インデックス）を返す。"""
    if not lines or not _YAML_FM_OPEN_RE.match(lines[0]):
        return 0
    for idx in range(1, len(lines)):
        if _YAML_FM_CLOSE_RE.match(lines[idx]):
            return idx + 1
    return 0


def _build_comment_fence_close_index(
    lines: list[str],
) -> dict[tuple[int, str], list[tuple[int, int]]]:
    """インデント 4 以上の閉じフェンス候補を (indent, char) -> [(line_idx, fence_len)] で前計算する。"""
    index: dict[tuple[int, str], list[tuple[int, int]]] = {}
    for idx, raw in enumerate(lines):
        lead = _leading_spaces(raw)
        if lead < INDENT_SIZE or lead >= len(raw):
            continue
        ch = raw[lead]
        if ch not in ("`", "~"):
            continue
        k = lead
        n = len(raw)
        while k < n and raw[k] == ch:
            k += 1
        flen = k - lead
        if flen >= 3 and raw[k:].strip(" \t") == "":
            index.setdefault((lead, ch), []).append((idx, flen))
    return index


def _has_matching_comment_fence_close(
    close_index: dict[tuple[int, str], list[tuple[int, int]]],
    start_idx: int,
    indent: int,
    fence_char: str,
    fence_len: int,
) -> bool:
    """start_idx より後に対応するコメント内終了フェンスが存在するか判定する。"""
    candidates = close_index.get((indent, fence_char))
    if not candidates:
        return False
    # 二分探索で start_idx より後の最初の候補から確認
    lo, hi = 0, len(candidates)
    while lo < hi:
        mid = (lo + hi) // 2
        if candidates[mid][0] <= start_idx:
            lo = mid + 1
        else:
            hi = mid
    for j in range(lo, len(candidates)):
        if candidates[j][1] >= fence_len:
            return True
    return False


def parse_document(
    lines: list[str],
    *,
    newline: str = "\n",
    has_trailing_newline: bool = True,
    date_format: str = DEFAULT_DATE_FORMAT,
    has_bom: bool = False,
) -> ParsedDocument:
    """行リストを 1 パス O(N) で解析し ParsedDocument を構築する。"""
    validate_date_format(date_format)
    n = len(lines)
    line_infos: list[LineInfo] = []

    # 先頭 YAML front matter 範囲（偽の Setext 見出し誤認を防止）
    front_matter_lines = _detect_yaml_front_matter_lines(lines)

    # トップレベルコードブロック状態
    top_fence: tuple[str, int] | None = None
    top_fence_start_idx: int | None = None

    # 複数行コメント状態
    comment_owner_idx: int | None = None
    comment_indent: int | None = None
    comment_fence: tuple[str, int] | None = None
    comment_close_index: dict[tuple[int, str], list[tuple[int, int]]] | None = None
    unclosed_comment_fences: list[int] = []

    # 1 パス目: 行種別・複数行コメント範囲・コードブロック判定
    for idx, raw in enumerate(lines):
        lead = _leading_spaces(raw)

        # YAML front matter 内はタスク・見出し・コードブロックとして解釈しない
        if idx < front_matter_lines:
            line_infos.append(
                LineInfo(line_idx=idx, raw=raw, kind=LineKind.OTHER, indent=lead, body=raw)
            )
            continue

        # トップレベルフェンス継続中
        if top_fence is not None:
            if _is_top_fence_close(raw, top_fence[0], top_fence[1]):
                top_fence = None
                top_fence_start_idx = None
            line_infos.append(
                LineInfo(line_idx=idx, raw=raw, kind=LineKind.CODE_BLOCK, indent=lead)
            )
            comment_owner_idx = None
            comment_indent = None
            comment_fence = None
            continue

        # 複数行コメント内コードブロック継続中
        if comment_fence is not None and comment_indent is not None:
            info = LineInfo(
                line_idx=idx,
                raw=raw,
                kind=LineKind.MULTILINE_COMMENT,
                indent=lead,
                body=raw,
                in_comment_fence=True,
            )
            if lead == comment_indent and _is_fence_close(
                raw[comment_indent:], comment_fence[0], comment_fence[1]
            ):
                comment_fence = None
            line_infos.append(info)
            if comment_owner_idx is not None:
                owner = line_infos[comment_owner_idx]
                if owner.multiline_comment_range is None:
                    owner.multiline_comment_range = (idx, idx)
                else:
                    owner.multiline_comment_range = (
                        owner.multiline_comment_range[0],
                        idx,
                    )
            continue

        # トップレベルフェンス開始チェック（0〜3 スペース）
        if lead <= 3:
            opened = _match_fence_open(raw[lead:])
            if opened is not None:
                top_fence = opened
                top_fence_start_idx = idx
                comment_owner_idx = None
                comment_indent = None
                comment_fence = None
                line_infos.append(
                    LineInfo(
                        line_idx=idx,
                        raw=raw,
                        kind=LineKind.CODE_BLOCK,
                        indent=lead,
                    )
                )
                continue

        # タスク行・1 行コメント行判定（複数行コメントより優先してタスク/コメント開始を識別）
        m_task = _TASK_LINE_RE.match(raw)
        if m_task is not None:
            indent_str, state_char, rest = m_task.groups()
            task_indent = len(indent_str)
            body = rest if rest is not None else ""
            has_star, priority = parse_flags(body)
            line_infos.append(
                LineInfo(
                    line_idx=idx,
                    raw=raw,
                    kind=LineKind.TASK,
                    indent=task_indent,
                    state=STATE_CHAR_TO_STATE[state_char],
                    body=body,
                    has_star=has_star,
                    priority=priority,
                )
            )
            comment_owner_idx = idx
            comment_indent = task_indent + INDENT_SIZE
            comment_fence = None
            continue

        m_comment = _COMMENT_LINE_RE.match(raw)
        if m_comment is not None:
            indent_str, body = m_comment.groups()
            comm_indent = len(indent_str)
            has_star, priority = parse_flags(body)
            line_infos.append(
                LineInfo(
                    line_idx=idx,
                    raw=raw,
                    kind=LineKind.COMMENT,
                    indent=comm_indent,
                    body=body,
                    has_star=has_star,
                    priority=priority,
                )
            )
            comment_owner_idx = idx
            comment_indent = comm_indent + INDENT_SIZE
            comment_fence = None
            continue

        # 複数行コメント判定（インデント M の非タスク・非 /// 行、M スペースのみ行を含む）
        if (
            comment_indent is not None
            and len(raw) >= comment_indent
            and lead == comment_indent
            and (len(raw) == comment_indent or raw[comment_indent] != "\t")
        ):
            opened_inner = _match_fence_open(raw[comment_indent:])
            in_fence = False
            if opened_inner is not None:
                # 閉じフェンスが無い未閉じコメントフェンスは後続巻き込み防止のため通常行扱いとする
                if comment_close_index is None:
                    comment_close_index = _build_comment_fence_close_index(lines)
                if _has_matching_comment_fence_close(
                    comment_close_index,
                    idx,
                    comment_indent,
                    opened_inner[0],
                    opened_inner[1],
                ):
                    comment_fence = opened_inner
                    in_fence = True
                else:
                    unclosed_comment_fences.append(idx)
            line_infos.append(
                LineInfo(
                    line_idx=idx,
                    raw=raw,
                    kind=LineKind.MULTILINE_COMMENT,
                    indent=lead,
                    body=raw,
                    in_comment_fence=in_fence,
                )
            )
            if comment_owner_idx is not None:
                owner = line_infos[comment_owner_idx]
                if owner.multiline_comment_range is None:
                    owner.multiline_comment_range = (idx, idx)
                else:
                    owner.multiline_comment_range = (
                        owner.multiline_comment_range[0],
                        idx,
                    )
            continue

        # 複数行コメント終了
        comment_owner_idx = None
        comment_indent = None
        comment_fence = None

        # ATX 見出し判定
        m_atx = _ATX_HEADING_RE.match(raw)
        if m_atx is not None:
            line_infos.append(
                LineInfo(
                    line_idx=idx,
                    raw=raw,
                    kind=LineKind.HEADING,
                    indent=lead,
                    body=m_atx.group(2).strip(),
                )
            )
            continue

        # 空行判定
        if _EMPTY_LINE_RE.match(raw):
            line_infos.append(
                LineInfo(line_idx=idx, raw=raw, kind=LineKind.EMPTY, indent=lead)
            )
            continue

        # その他（Setext 見出し候補を含む）
        line_infos.append(
            LineInfo(
                line_idx=idx, raw=raw, kind=LineKind.OTHER, indent=lead, body=raw
            )
        )

    # Setext 見出し検出（YAML front matter 外の OTHER 行直後に =+ / -+ のみ行が続く場合）
    setext_levels: dict[int, int] = {}
    idx = front_matter_lines
    while idx + 1 < n:
        cur = line_infos[idx]
        nxt = line_infos[idx + 1]
        if (
            cur.kind == LineKind.OTHER
            and nxt.kind == LineKind.OTHER
            and _SETEXT_UNDERLINE_RE.match(nxt.raw)
        ):
            m_ul = _SETEXT_UNDERLINE_RE.match(nxt.raw)
            assert m_ul is not None
            cur.kind = LineKind.HEADING
            cur.body = cur.raw.strip()
            nxt.kind = LineKind.SETEXT_UNDERLINE
            setext_levels[idx] = 1 if m_ul.group(1)[0] == "=" else 2
            idx += 2
            continue
        idx += 1

    # 見出しリスト・範囲・階層パス構築（スタックによる O(N) 走査）
    raw_headings: list[dict[str, object]] = []
    heading_stack: list[int] = []  # raw_headings のインデックスのスタック

    for info in line_infos:
        if info.kind == LineKind.HEADING:
            if info.line_idx in setext_levels:
                level = setext_levels[info.line_idx]
                is_setext = True
                underline_idx: int | None = info.line_idx + 1
                content_start = info.line_idx + 2
                text = info.body
            else:
                m_atx = _ATX_HEADING_RE.match(info.raw)
                assert m_atx is not None
                level = len(m_atx.group(1))
                is_setext = False
                underline_idx = None
                content_start = info.line_idx + 1
                text = m_atx.group(2).strip()

            # 直前の任意見出しの direct_end を確定
            if raw_headings:
                raw_headings[-1]["direct_end"] = info.line_idx - 1

            # 同レベル以上の見出しをスタックからポップし section_end を確定
            while heading_stack and int(raw_headings[heading_stack[-1]]["level"]) >= level:
                popped = heading_stack.pop()
                raw_headings[popped]["section_end"] = info.line_idx - 1

            parent_path: tuple[tuple[int, str], ...] = (
                raw_headings[heading_stack[-1]]["path"]  # type: ignore[assignment]
                if heading_stack
                else ()
            )
            h_idx = len(raw_headings)
            raw_headings.append(
                {
                    "index": h_idx,
                    "line_idx": info.line_idx,
                    "underline_idx": underline_idx,
                    "level": level,
                    "text": text,
                    "is_setext": is_setext,
                    "content_start": content_start,
                    "section_end": n - 1,
                    "direct_end": n - 1,
                    "path": parent_path + ((level, text),),
                }
            )
            info.heading_idx = h_idx
            # 見出し行自身は親見出しに包含される（自身は含まない）
            info.enclosing_headings = tuple(heading_stack)
            heading_stack.append(h_idx)
        elif info.kind == LineKind.SETEXT_UNDERLINE:
            # 下線行は対応する Setext 見出しと同じ包含見出し（親まで）
            info.enclosing_headings = (
                tuple(heading_stack[:-1]) if heading_stack else ()
            )
        else:
            info.enclosing_headings = tuple(heading_stack)

    headings = [
        HeadingInfo(
            index=int(h["index"]),  # type: ignore[arg-type]
            line_idx=int(h["line_idx"]),  # type: ignore[arg-type]
            underline_idx=h["underline_idx"],  # type: ignore[arg-type]
            level=int(h["level"]),  # type: ignore[arg-type]
            text=str(h["text"]),
            is_setext=bool(h["is_setext"]),
            content_start=int(h["content_start"]),  # type: ignore[arg-type]
            section_end=int(h["section_end"]),  # type: ignore[arg-type]
            direct_end=int(h["direct_end"]),  # type: ignore[arg-type]
            path=h["path"],  # type: ignore[arg-type]
        )
        for h in raw_headings
    ]

    # 親子タスク・ルート親タスク索引構築（見出しでリセット、O(N)）
    task_stack: list[tuple[int, int]] = []  # (indent, line_idx)
    current_root: int | None = None
    for info in line_infos:
        if info.kind in (LineKind.HEADING, LineKind.SETEXT_UNDERLINE):
            task_stack.clear()
            current_root = None
            continue
        if info.kind == LineKind.TASK:
            while task_stack and task_stack[-1][0] >= info.indent:
                task_stack.pop()
            info.parent_task_idx = task_stack[-1][1] if task_stack else None
            info.root_task_idx = current_root if info.indent > 0 else None
            task_stack.append((info.indent, info.line_idx))
            if info.indent == 0:
                current_root = info.line_idx
        elif info.kind in (LineKind.COMMENT, LineKind.MULTILINE_COMMENT):
            # 直近のインデント浅タスクを親とする（スタックは変更しない）
            parent_idx: int | None = None
            for t_indent, t_idx in reversed(task_stack):
                if t_indent < info.indent:
                    parent_idx = t_idx
                    break
            info.parent_task_idx = parent_idx
            info.root_task_idx = current_root if info.indent > 0 else None

    return ParsedDocument(
        lines=line_infos,
        headings=headings,
        newline=newline,
        has_trailing_newline=has_trailing_newline,
        date_format=date_format,
        has_bom=has_bom,
        unclosed_top_fence_idx=top_fence_start_idx if top_fence is not None else None,
        unclosed_comment_fences=tuple(unclosed_comment_fences),
        front_matter_lines=front_matter_lines,
    )


# ============================================================================
# Section 4: DSL Compiler & Display Context
# レガシー・括弧付き論理式コンパイラ、CLI 条件合成、表示コンテキスト計算。
# ============================================================================


LinePredicate = Callable[[ParsedDocument, int], bool]


@dataclass(frozen=True)
class FilterConfig:
    """DSL コンパイルおよび評価に用いる設定。"""

    today: date
    date_format: str = DEFAULT_DATE_FORMAT
    week_start: int = DEFAULT_WEEK_START
    case_sensitive: bool = False


_NON_NEG_INT_RE = re.compile(r"^[0-9]+$")
_PRIORITY_SPEC_RE = re.compile(r"^(>=|<=|>|<|=)?([123])$")
_TAG_KEY_RE = re.compile(r"^[a-zA-Z0-9_-]+$")
_NUMERIC_OPS = frozenset({">", "<", "=", ">=", "<="})
_INVALID_OP_CANDIDATES = frozenset({"!=", "==", "<>", "~="})


def _parse_non_neg_int(raw: str, label: str) -> int:
    """0 以上の厳密な ASCII 整数を解析する。"""
    if not _NON_NEG_INT_RE.match(raw):
        raise DslSyntaxError(f"{label} には 0 以上の整数を指定してください: '{raw}'")
    return int(raw)


def _compile_regex(pattern: str, *, case_sensitive: bool) -> re.Pattern[str]:
    """正規表現をコンパイルし、不正な場合は DslSyntaxError を送出する。"""
    flags = 0 if case_sensitive else re.IGNORECASE
    try:
        return re.compile(pattern, flags)
    except re.error as exc:
        raise DslSyntaxError(
            f"不正な正規表現です '{pattern}': {exc}"
        ) from exc


def _days_to_week_end(today: date, week_start: int) -> int:
    """today から今週最終日までの日数（0..6）を返す。"""
    # Python weekday(): 月=0..日=6 → 日=0..土=6 へ変換
    today_wday = (today.weekday() + 1) % 7
    return ((week_start + 6) - today_wday) % 7


def _days_to_month_end(today: date) -> int:
    """today から今月末日までの日数を返す。"""
    last_day = calendar.monthrange(today.year, today.month)[1]
    return last_day - today.day


def _compile_date_condition(
    kind: str, cond_str: str, config: FilterConfig
) -> Callable[[date], bool]:
    """due-date / start-date / done-date の条件文字列を日付述語へコンパイルする。"""
    if not cond_str:
        raise DslSyntaxError(f"{kind}-date の条件が空です。")
    validate_date_format(config.date_format)

    today = config.today
    week_end = _days_to_week_end(today, config.week_start)
    month_end = _days_to_month_end(today)

    if kind == "due" and cond_str == "overdue":
        return lambda target: (target - today).days < 0
    if kind in ("start", "done") and cond_str == "passed":
        return lambda target: (target - today).days < 0
    if kind == "start" and cond_str == "not-yet":
        return lambda target: (target - today).days > 0
    if cond_str == "today":
        return lambda target: (target - today).days == 0
    if cond_str == "tomorrow":
        return lambda target: (target - today).days == 1
    if cond_str == "this-week":
        return lambda target: 0 <= (target - today).days <= week_end
    if cond_str == "this-month":
        return lambda target: 0 <= (target - today).days <= month_end

    if cond_str.startswith("before:"):
        date_str = cond_str[len("before:") :]
        limit = parse_date_with_format(date_str, config.date_format)
        if limit is None:
            raise DslSyntaxError(
                f"{kind}-date:before の日付が不正です: '{date_str}'"
            )
        return lambda target, lim=limit: target < lim

    if cond_str.startswith("after:"):
        date_str = cond_str[len("after:") :]
        limit = parse_date_with_format(date_str, config.date_format)
        if limit is None:
            raise DslSyntaxError(
                f"{kind}-date:after の日付が不正です: '{date_str}'"
            )
        return lambda target, lim=limit: target > lim

    if cond_str.startswith("between:"):
        rest = cond_str[len("between:") :]
        parts = rest.split(":")
        if len(parts) != 2:
            raise DslSyntaxError(
                f"{kind}-date:between の書式が不正です: '{cond_str}'"
            )
        start_d = parse_date_with_format(parts[0], config.date_format)
        end_d = parse_date_with_format(parts[1], config.date_format)
        if start_d is None or end_d is None:
            raise DslSyntaxError(
                f"{kind}-date:between の日付が不正です: '{cond_str}'"
            )
        if start_d > end_d:
            raise DslSyntaxError(
                f"{kind}-date:between の開始日が終了日より後です: "
                f"'{parts[0]}' > '{parts[1]}'"
            )
        return lambda target, s=start_d, e=end_d: s <= target <= e

    if cond_str.startswith("within:"):
        n_str = cond_str[len("within:") :]
        days = _parse_non_neg_int(n_str, f"{kind}-date:within")
        return lambda target, d=days: 0 <= (target - today).days <= d

    if cond_str.startswith("recent:"):
        n_str = cond_str[len("recent:") :]
        days = _parse_non_neg_int(n_str, f"{kind}-date:recent")
        return lambda target, d=days: 0 <= (today - target).days <= d

    if cond_str.startswith("past:"):
        n_str = cond_str[len("past:") :]
        days = _parse_non_neg_int(n_str, f"{kind}-date:past")
        return lambda target, d=days: (today - target).days >= d

    exact = parse_date_with_format(cond_str, config.date_format)
    if exact is not None:
        return lambda target, ex=exact: target == ex

    raise DslSyntaxError(f"{kind}-date の条件が不正です: '{cond_str}'")


def _split_multi_values(arg: str, label: str) -> list[str]:
    """カンマまたは縦棒区切りの複数値を分割・検証する。"""
    if not arg.strip():
        raise DslSyntaxError(f"{label} の値が空です。")
    sep = "|" if "|" in arg else ","
    raw_items = [item.strip() for item in arg.split(sep)]
    if any(not item for item in raw_items):
        raise DslSyntaxError(f"{label} に空の値が含まれています: '{arg}'")
    return raw_items


def _line_has_tag(doc: ParsedDocument, line_idx: int, spec: str) -> bool:
    """行が指定タグ（NAME または NAME:VALUE）を持つか判定する。"""
    tags = doc.line_tags(line_idx)
    if not tags:
        return False
    if ":" in spec:
        want_name, want_val = spec.split(":", 1)
        want_name_l = want_name.lower()
        for name, val in tags:
            if name.lower() == want_name_l and val == want_val:
                return True
        return False
    want_name_l = spec.lower()
    return any(name.lower() == want_name_l for name, _ in tags)


def _line_has_person(doc: ParsedDocument, line_idx: int, person: str) -> bool:
    """行が指定担当者を持つか判定する（大文字小文字区別なし）。"""
    want = person.lower()
    return any(p.lower() == want for p in doc.line_persons(line_idx))


def _compile_simple_pattern(name: str) -> LinePredicate:
    """単純パターン（14 種）を述語へコンパイルする。"""
    if name in STATE_NAME_TO_STATE:
        want_state = STATE_NAME_TO_STATE[name]
        return (
            lambda doc, idx, st=want_state: doc.lines[idx].kind == LineKind.TASK
            and doc.lines[idx].state == st
        )
    if name == "priority":
        return (
            lambda doc, idx: doc.lines[idx].kind
            in (LineKind.TASK, LineKind.COMMENT)
            and doc.lines[idx].priority > 0
        )
    if name == "star":
        return (
            lambda doc, idx: doc.lines[idx].kind
            in (LineKind.TASK, LineKind.COMMENT)
            and doc.lines[idx].has_star
        )
    if name == "has-multiline-comment":
        return (
            lambda doc, idx: doc.lines[idx].multiline_comment_range is not None
        )
    if name == "task":
        return lambda doc, idx: doc.lines[idx].kind == LineKind.TASK
    if name == "comment":
        return lambda doc, idx: doc.lines[idx].kind == LineKind.COMMENT
    if name == "multiline-comment":
        return lambda doc, idx: doc.lines[idx].kind == LineKind.MULTILINE_COMMENT
    if name == "heading":
        return lambda doc, idx: doc.lines[idx].kind == LineKind.HEADING
    if name == "empty-line":
        return lambda doc, idx: doc.lines[idx].kind == LineKind.EMPTY
    if name == "any-line":
        return lambda _doc, _idx: True
    raise DslSyntaxError(f"未知のパターンです: '{name}'")


def _compare_numeric(actual: float, op: str, target: float) -> bool:
    """有限数値同士の比較を行う。"""
    if op == ">":
        return actual > target
    if op == "<":
        return actual < target
    if op == "=":
        return actual == target
    if op == ">=":
        return actual >= target
    return actual <= target


def _compile_tag_value(arg: str) -> LinePredicate:
    """tag-value:KEY SPEC をコンパイルする。"""
    if " " not in arg:
        raise DslSyntaxError(
            f"tag-value は 'KEY SPEC' の形式で指定してください: '{arg}'"
        )
    key, spec = arg.split(" ", 1)
    if not _TAG_KEY_RE.match(key):
        raise DslSyntaxError(f"tag-value のキー名が不正です: '{key}'")
    if not spec:
        raise DslSyntaxError(f"tag-value の条件が空です: '{arg}'")
    key_lower = key.lower()

    if spec.startswith("(") and spec.endswith(")"):
        inner = spec[1:-1].strip()
        if not inner:
            raise DslSyntaxError(f"tag-value の括弧内が空です: '{arg}'")
        tokens = inner.split()
        if len(tokens) == 2 and (
            tokens[0] in _NUMERIC_OPS or tokens[0] in _INVALID_OP_CANDIDATES
        ):
            op, num_str = tokens[0], tokens[1]
            if op not in _NUMERIC_OPS:
                raise DslSyntaxError(
                    f"tag-value の比較演算子が不正です: '{op}'"
                )
            try:
                threshold = float(num_str)
            except ValueError as exc:
                raise DslSyntaxError(
                    f"tag-value の比較数値が不正です: '{num_str}'"
                ) from exc
            if not math.isfinite(threshold):
                raise DslSyntaxError(
                    f"tag-value の比較数値には有限値を指定してください: '{num_str}'"
                )

            def _pred_num(
                doc: ParsedDocument,
                idx: int,
                k: str = key_lower,
                o: str = op,
                th: float = threshold,
            ) -> bool:
                for name, val in doc.line_tags(idx):
                    if name.lower() == k and val is not None:
                        try:
                            num = float(val)
                        except ValueError:
                            continue
                        if math.isfinite(num) and _compare_numeric(num, o, th):
                            return True
                return False

            return _pred_num

        allowed = frozenset(tokens)

        def _pred_or(
            doc: ParsedDocument,
            idx: int,
            k: str = key_lower,
            vals: frozenset[str] = allowed,
        ) -> bool:
            for name, val in doc.line_tags(idx):
                if name.lower() == k and val is not None and val in vals:
                    return True
            return False

        return _pred_or

    def _pred_exact(
        doc: ParsedDocument,
        idx: int,
        k: str = key_lower,
        expected: str = spec,
    ) -> bool:
        for name, val in doc.line_tags(idx):
            if name.lower() == k and val is not None and val == expected:
                return True
        return False

    return _pred_exact


def _compile_arg_pattern(
    kind: str, arg: str, config: FilterConfig
) -> LinePredicate:
    """引数付きパターン（19 種）を述語へコンパイルする。"""
    if kind not in ARG_PATTERNS:
        raise DslSyntaxError(f"未知のパターン種類です: '{kind}'")

    if kind == "tag":
        clean = arg.lstrip("#")
        if not clean:
            raise DslSyntaxError("tag の値が空です。")
        return lambda doc, idx, t=clean: _line_has_tag(doc, idx, t)

    if kind == "person":
        clean = arg.lstrip("@")
        if not clean:
            raise DslSyntaxError("person の値が空です。")
        return lambda doc, idx, p=clean: _line_has_person(doc, idx, p)

    if kind == "priority":
        match = _PRIORITY_SPEC_RE.match(arg)
        if not match:
            raise DslSyntaxError(
                f"priority の指定が不正です（1〜3 または >/<=/=/等 + 1〜3）: '{arg}'"
            )
        op = match.group(1) or "="
        level = int(match.group(2))
        return (
            lambda doc, idx, o=op, lv=level: doc.lines[idx].kind
            in (LineKind.TASK, LineKind.COMMENT)
            and doc.lines[idx].priority > 0
            and _compare_numeric(float(doc.lines[idx].priority), o, float(lv))
        )

    if kind == "text":
        if not arg:
            raise DslSyntaxError("text の文字列が空です。")
        if config.case_sensitive:
            return (
                lambda doc, idx, needle=arg: doc.lines[idx].kind
                in (LineKind.TASK, LineKind.COMMENT)
                and needle in doc.lines[idx].raw
            )
        needle_l = arg.lower()
        return (
            lambda doc, idx, nl=needle_l: doc.lines[idx].kind
            in (LineKind.TASK, LineKind.COMMENT)
            and nl in doc.lines[idx].raw.lower()
        )

    if kind == "regexp":
        if not arg:
            raise DslSyntaxError("regexp のパターンが空です。")
        regex = _compile_regex(arg, case_sensitive=config.case_sensitive)
        return (
            lambda doc, idx, rx=regex: doc.lines[idx].kind
            in (LineKind.TASK, LineKind.COMMENT)
            and rx.search(doc.lines[idx].raw) is not None
        )

    if kind == "level":
        want_level = _parse_non_neg_int(arg, "level")
        return (
            lambda doc, idx, lv=want_level: (
                doc.lines[idx].indent // INDENT_SIZE
            )
            == lv
        )

    if kind == "heading":
        if not arg:
            raise DslSyntaxError("heading の正規表現が空です。")
        regex = _compile_regex(arg, case_sensitive=config.case_sensitive)
        cache_doc_id: list[int | None] = [None]
        matched_set: list[frozenset[int]] = [frozenset()]

        def _pred_heading(doc: ParsedDocument, idx: int) -> bool:
            doc_id = id(doc)
            if cache_doc_id[0] != doc_id:
                cache_doc_id[0] = doc_id
                matched_set[0] = frozenset(
                    h.index for h in doc.headings if regex.search(h.text)
                )
            info = doc.lines[idx]
            if info.kind not in (
                LineKind.TASK,
                LineKind.COMMENT,
                LineKind.MULTILINE_COMMENT,
            ):
                return False
            mset = matched_set[0]
            return any(h_idx in mset for h_idx in info.enclosing_headings)

        return _pred_heading

    if kind == "due-date":
        date_pred = _compile_date_condition("due", arg, config)

        def _pred_due(doc: ParsedDocument, idx: int) -> bool:
            _, due_d = doc.line_dates(idx)
            return due_d is not None and date_pred(due_d)

        return _pred_due

    if kind == "start-date":
        date_pred = _compile_date_condition("start", arg, config)

        def _pred_start(doc: ParsedDocument, idx: int) -> bool:
            start_d, _ = doc.line_dates(idx)
            return start_d is not None and date_pred(start_d)

        return _pred_start

    if kind == "done-date":
        date_pred = _compile_date_condition("done", arg, config)

        def _pred_done(doc: ParsedDocument, idx: int) -> bool:
            done_d = doc.line_done_date(idx)
            return done_d is not None and date_pred(done_d)

        return _pred_done

    if kind == "tag-value":
        return _compile_tag_value(arg)

    if kind == "state-any":
        values = _split_multi_values(arg, "state-any")
        states: set[TaskState] = set()
        for val in values:
            if val not in STATE_NAME_TO_STATE:
                raise DslSyntaxError(f"state-any に未知の状態です: '{val}'")
            states.add(STATE_NAME_TO_STATE[val])
        frozen_states = frozenset(states)
        return (
            lambda doc, idx, sts=frozen_states: doc.lines[idx].kind
            == LineKind.TASK
            and doc.lines[idx].state in sts
        )

    if kind == "has-any-flag":
        values = _split_multi_values(arg, "has-any-flag")
        for val in values:
            if val not in VALID_FLAG_NAMES:
                raise DslSyntaxError(
                    f"has-any-flag に未知のフラグです: '{val}'"
                )
        want_star = "star" in values
        want_prio = "priority" in values
        return (
            lambda doc, idx, ws=want_star, wp=want_prio: doc.lines[idx].kind
            in (LineKind.TASK, LineKind.COMMENT)
            and (
                (ws and doc.lines[idx].has_star)
                or (wp and doc.lines[idx].priority > 0)
            )
        )

    if kind == "has-any-tag":
        values = [v.lstrip("#") for v in _split_multi_values(arg, "has-any-tag")]
        if any(not v for v in values):
            raise DslSyntaxError(f"has-any-tag に空のタグがあります: '{arg}'")
        return lambda doc, idx, vs=tuple(values): any(
            _line_has_tag(doc, idx, v) for v in vs
        )

    if kind == "has-all-tags":
        values = [
            v.lstrip("#") for v in _split_multi_values(arg, "has-all-tags")
        ]
        if any(not v for v in values):
            raise DslSyntaxError(f"has-all-tags に空のタグがあります: '{arg}'")
        return lambda doc, idx, vs=tuple(values): all(
            _line_has_tag(doc, idx, v) for v in vs
        )

    if kind == "has-any-person":
        values = [
            v.lstrip("@") for v in _split_multi_values(arg, "has-any-person")
        ]
        if any(not v for v in values):
            raise DslSyntaxError(
                f"has-any-person に空の担当者があります: '{arg}'"
            )
        return lambda doc, idx, vs=tuple(values): any(
            _line_has_person(doc, idx, v) for v in vs
        )

    if kind == "parent-task-regexp":
        if not arg:
            raise DslSyntaxError("parent-task-regexp の正規表現が空です。")
        regex = _compile_regex(arg, case_sensitive=config.case_sensitive)

        def _pred_parent(doc: ParsedDocument, idx: int) -> bool:
            info = doc.lines[idx]
            if info.kind == LineKind.TASK and regex.search(info.raw):
                return True
            if info.parent_task_idx is not None:
                return regex.search(doc.lines[info.parent_task_idx].raw) is not None
            return False

        return _pred_parent

    if kind == "root-task-regexp":
        if not arg:
            raise DslSyntaxError("root-task-regexp の正規表現が空です。")
        regex = _compile_regex(arg, case_sensitive=config.case_sensitive)

        def _pred_root(doc: ParsedDocument, idx: int) -> bool:
            info = doc.lines[idx]
            if (
                info.kind == LineKind.TASK
                and info.indent == 0
                and regex.search(info.raw)
            ):
                return True
            if info.root_task_idx is not None:
                return regex.search(doc.lines[info.root_task_idx].raw) is not None
            return False

        return _pred_root

    if kind == "multiline-comment-contains":
        if not arg:
            raise DslSyntaxError(
                "multiline-comment-contains の正規表現が空です。"
            )
        regex = _compile_regex(arg, case_sensitive=config.case_sensitive)

        def _pred_mlc(doc: ParsedDocument, idx: int) -> bool:
            rng = doc.lines[idx].multiline_comment_range
            if rng is None:
                return False
            start_i, end_i = rng
            for k in range(start_i, end_i + 1):
                if regex.search(doc.lines[k].raw):
                    return True
            return False

        return _pred_mlc

    raise DslSyntaxError(f"未知のパターン種類です: '{kind}'")


def _starts_with_legacy_logic(s: str) -> str | None:
    """文字列がレガシー論理演算子（and:/or:/not:）で始まる場合、その演算子名を返す。"""
    for op in ("and:", "or:", "not:"):
        if s.startswith(op):
            return op[:-1]
    return None


def split_legacy_logic_args(args_str: str) -> list[str]:
    """altodo--split-logic-args 互換でレガシー論理演算の引数をカンマ分割する。"""
    if not args_str:
        raise DslSyntaxError("論理演算の引数が空です。")
    result: list[str] = []
    current_start = 0
    depth = 0
    i = 0
    n = len(args_str)
    while i < n:
        ch = args_str[i]
        if ch == ",":
            if depth == 0:
                part = args_str[current_start:i].strip()
                if not part:
                    raise DslSyntaxError(
                        f"論理演算に空のオペランドがあります: '{args_str}'"
                    )
                result.append(part)
                current_start = i + 1
            elif depth == 1:
                rest = args_str[i + 1 :].lstrip(" \t")
                if _starts_with_legacy_logic(rest) is not None:
                    part = args_str[current_start:i].strip()
                    if not part:
                        raise DslSyntaxError(
                            f"論理演算に空のオペランドがあります: '{args_str}'"
                        )
                    result.append(part)
                    current_start = i + 1
                    depth = 0
            i += 1
            continue

        # 現在の区切り先頭から見たネスト論理演算子を検出（i == 0 は current_start == 0 のため左辺で真）
        if i == current_start or args_str[i - 1] in (",", " ", "\t"):
            if _starts_with_legacy_logic(args_str[i:]) is not None:
                depth += 1
        i += 1

    last = args_str[current_start:].strip()
    if not last:
        raise DslSyntaxError(
            f"論理演算に空のオペランドがあります: '{args_str}'"
        )
    result.append(last)
    return result


# ========================================
# 括弧付き論理式構文の自動判別・字句解析・構文解析
# ========================================

_WORD_LOGIC_RE = re.compile(r"(?:^|[ \t(])(?:and|or)(?:$|[ \t)])")


def _has_quoted_arg_followed_by_expr(pattern: str, colon_pos: int) -> bool:
    """SPACE_ARG_PATTERN:"..." の直後に論理演算子や括弧が続くか判定する。"""
    if colon_pos + 1 >= len(pattern) or pattern[colon_pos + 1] != '"':
        return False
    i = colon_pos + 2
    n = len(pattern)
    closed = False
    while i < n:
        ch = pattern[i]
        if ch == "\\":
            i += 2
            continue
        if ch == '"':
            closed = True
            i += 1
            break
        i += 1
    if not closed:
        # 未閉引用符の後に論理演算子らしき語があるなら式として検出しエラーにする
        return _WORD_LOGIC_RE.search(pattern[colon_pos + 2 :]) is not None
    tail = pattern[i:].lstrip(" \t")
    if not tail:
        return True  # 単一のクォート引数付きアトムも式パーサでデクォートさせる
    return (
        tail.startswith(("and ", "or ", "and(", "or(", ")"))
        or tail in ("and", "or")
        or _WORD_LOGIC_RE.search(tail) is not None
    )


def is_expression_syntax(pattern: str) -> bool:
    """仕様 3.5.2 の規則で括弧付き論理式構文として解析すべきか自動判別する。"""
    if _starts_with_legacy_logic(pattern) is not None:
        return False
    if pattern.startswith("(") or pattern.startswith("not ") or pattern.startswith("not("):
        return True
    colon_pos = pattern.find(":")
    if colon_pos != -1:
        head = pattern[:colon_pos]
        if head in SPACE_ARG_PATTERNS:
            return _has_quoted_arg_followed_by_expr(pattern, colon_pos)
    if "(" in pattern or ")" in pattern:
        return True
    if _WORD_LOGIC_RE.search(pattern):
        return True
    return False


@dataclass(frozen=True)
class _Token:
    kind: str  # "LPAREN", "RPAREN", "AND", "OR", "NOT", "ATOM"
    value: str
    is_quoted_atom: bool = False


def _tokenize_expression(expr: str) -> list[_Token]:
    """括弧付き論理式をトークン列へ分解する。"""
    tokens: list[_Token] = []
    i = 0
    n = len(expr)
    while i < n:
        ch = expr[i]
        if ch in (" ", "\t"):
            i += 1
            continue
        if ch == "(":
            tokens.append(_Token("LPAREN", "("))
            i += 1
            continue
        if ch == ")":
            tokens.append(_Token("RPAREN", ")"))
            i += 1
            continue
        if ch == '"':
            raise DslSyntaxError(
                f"パターン種別の前に引用符は置けません: '{expr}'"
            )

        # アトムまたはキーワードを読み取る
        start = i
        while i < n and expr[i] not in (" ", "\t", "(", ")", ":"):
            if expr[i] == '"':
                raise DslSyntaxError(
                    f"不正な位置に引用符があります: '{expr}'"
                )
            i += 1

        if i < n and expr[i] == ":":
            prefix = expr[start:i]
            i += 1  # skip ':'
            if i < n and expr[i] == '"':
                # クォート引数（\" と \\ をデコード）
                i += 1  # skip opening '"'
                buf: list[str] = []
                closed = False
                while i < n:
                    c = expr[i]
                    if c == "\\":
                        if i + 1 >= n:
                            raise DslSyntaxError(
                                f"末尾に不完全なエスケープがあります: '{expr}'"
                            )
                        nxt = expr[i + 1]
                        if nxt in ('"', "\\"):
                            buf.append(nxt)
                            i += 2
                            continue
                        raise DslSyntaxError(
                            f"サポートされないエスケープ '\\{nxt}' です: '{expr}'"
                        )
                    if c == '"':
                        closed = True
                        i += 1
                        break
                    buf.append(c)
                    i += 1
                if not closed:
                    raise DslSyntaxError(
                        f"閉じられていない引用符があります: '{expr}'"
                    )
                if i < n and expr[i] not in (" ", "\t", ")"):
                    raise DslSyntaxError(
                        f"閉じ引用符の直後に不正な文字があります: '{expr}'"
                    )
                tokens.append(
                    _Token("ATOM", f"{prefix}:{''.join(buf)}", is_quoted_atom=True)
                )
                continue

            # 非クォート引数（空白または括弧まで）
            arg_start = i
            while i < n and expr[i] not in (" ", "\t", "(", ")"):
                if expr[i] == '"':
                    raise DslSyntaxError(
                        f"引数途中の引用符は先頭からクォートしてください: '{expr}'"
                    )
                i += 1
            tokens.append(_Token("ATOM", f"{prefix}:{expr[arg_start:i]}"))
            continue

        word = expr[start:i]
        if word == "and":
            tokens.append(_Token("AND", word))
        elif word == "or":
            tokens.append(_Token("OR", word))
        elif word == "not":
            tokens.append(_Token("NOT", word))
        else:
            tokens.append(_Token("ATOM", word))

    return tokens


class _ExprParser:
    """括弧付き論理式の再帰下降パーサ（not > and > or、最大深さ 64）。"""

    def __init__(self, tokens: list[_Token], config: FilterConfig) -> None:
        self._tokens = tokens
        self._pos = 0
        self._config = config

    def _peek(self) -> _Token | None:
        if self._pos < len(self._tokens):
            return self._tokens[self._pos]
        return None

    def _advance(self) -> _Token:
        tok = self._tokens[self._pos]
        self._pos += 1
        return tok

    def parse(self) -> LinePredicate:
        if not self._tokens:
            raise DslSyntaxError("論理式が空です。")
        pred = self._parse_or(0)
        if self._peek() is not None:
            raise DslSyntaxError(
                f"余分なトークンがあります: '{self._peek().value}'"  # type: ignore[union-attr]
            )
        return pred

    def _parse_or(self, depth: int) -> LinePredicate:
        preds = [self._parse_and(depth)]
        while self._peek() is not None and self._peek().kind == "OR":  # type: ignore[union-attr]
            self._advance()
            preds.append(self._parse_and(depth))
        if len(preds) == 1:
            return preds[0]
        frozen = tuple(preds)
        return lambda doc, idx, ps=frozen: any(p(doc, idx) for p in ps)

    def _parse_and(self, depth: int) -> LinePredicate:
        preds = [self._parse_not(depth)]
        while self._peek() is not None and self._peek().kind == "AND":  # type: ignore[union-attr]
            self._advance()
            preds.append(self._parse_not(depth))
        if len(preds) == 1:
            return preds[0]
        frozen = tuple(preds)
        return lambda doc, idx, ps=frozen: all(p(doc, idx) for p in ps)

    def _parse_not(self, depth: int) -> LinePredicate:
        tok = self._peek()
        if tok is not None and tok.kind == "NOT":
            next_depth = depth + 1
            if next_depth > EXPR_MAX_DEPTH:
                raise DslSyntaxError(
                    f"論理演算の入れ子深さが上限 ({EXPR_MAX_DEPTH}) を超えています。"
                )
            self._advance()
            inner = self._parse_not(next_depth)
            return lambda doc, idx, p=inner: not p(doc, idx)
        return self._parse_primary(depth)

    def _parse_primary(self, depth: int) -> LinePredicate:
        tok = self._peek()
        if tok is None:
            raise DslSyntaxError("式が途中で終了しています。")
        if tok.kind == "LPAREN":
            next_depth = depth + 1
            if next_depth > EXPR_MAX_DEPTH:
                raise DslSyntaxError(
                    f"括弧の入れ子深さが上限 ({EXPR_MAX_DEPTH}) を超えています。"
                )
            self._advance()
            inner = self._parse_or(next_depth)
            closing = self._peek()
            if closing is None or closing.kind != "RPAREN":
                raise DslSyntaxError("閉じ括弧 ')' が不足しています。")
            self._advance()
            return inner
        if tok.kind == "ATOM":
            self._advance()
            return _compile_atom(tok.value, self._config)
        raise DslSyntaxError(f"予期しないトークンです: '{tok.value}'")


def _compile_atom(atom: str, config: FilterConfig) -> LinePredicate:
    """単一のアトム（単純パターンまたは 種類:引数）をコンパイルする。"""
    if ":" not in atom:
        if atom in SIMPLE_PATTERNS:
            return _compile_simple_pattern(atom)
        raise DslSyntaxError(f"未知のパターンです: '{atom}'")
    kind, arg = atom.split(":", 1)
    if kind in LEGACY_LOGIC_OPS:
        raise DslSyntaxError(
            f"論理式内にレガシー演算子 '{kind}:' は混在できません。"
        )
    return _compile_arg_pattern(kind, arg, config)


def _unquote_single_arg(arg: str) -> str:
    """単一パターンの先頭〜末尾が完全クォート（"..."）なら引用符とエスケープを解除する。"""
    if len(arg) < 2 or not (arg.startswith('"') and arg.endswith('"')):
        return arg
    buf: list[str] = []
    i = 1
    end = len(arg) - 1
    while i < end:
        c = arg[i]
        if c == "\\":
            if i + 1 >= end:
                raise DslSyntaxError(
                    f"末尾に不完全なエスケープがあります: '{arg}'"
                )
            nxt = arg[i + 1]
            if nxt in ('"', "\\"):
                buf.append(nxt)
                i += 2
                continue
            raise DslSyntaxError(
                f"サポートされないエスケープ '\\{nxt}' です: '{arg}'"
            )
        if c == '"':
            return arg
        buf.append(c)
        i += 1
    return "".join(buf)


def _compile_legacy(
    pattern: str, config: FilterConfig, depth: int
) -> LinePredicate:
    """レガシー論理演算または単一パターンをコンパイルする。"""
    op = _starts_with_legacy_logic(pattern)
    if op is not None:
        next_depth = depth + 1
        if next_depth > EXPR_MAX_DEPTH:
            raise DslSyntaxError(
                f"論理演算の入れ子深さが上限 ({EXPR_MAX_DEPTH}) を超えています。"
            )
        args_str = pattern[len(op) + 1 :]
        parts = split_legacy_logic_args(args_str)
        if op == "not":
            if len(parts) != 1:
                raise DslSyntaxError(
                    f"not: にはオペランドを 1 つだけ指定してください: '{pattern}'"
                )
            inner = _compile_legacy(parts[0], config, next_depth)
            return lambda doc, idx, p=inner: not p(doc, idx)
        compiled = tuple(
            _compile_legacy(part, config, next_depth) for part in parts
        )
        if op == "and":
            return lambda doc, idx, ps=compiled: all(p(doc, idx) for p in ps)
        return lambda doc, idx, ps=compiled: any(p(doc, idx) for p in ps)

    if ":" in pattern:
        kind, arg = pattern.split(":", 1)
        return _compile_arg_pattern(kind, _unquote_single_arg(arg), config)
    if pattern in SIMPLE_PATTERNS:
        return _compile_simple_pattern(pattern)
    raise DslSyntaxError(f"未知のパターンです: '{pattern}'")


def compile_single_pattern(
    kind: str, arg: str, config: FilterConfig
) -> LinePredicate:
    """引数付き単一パターンを式判別を経由せず直接コンパイルする（CLI 簡易オプション用）。"""
    return _compile_arg_pattern(kind, arg, config)


def compile_dsl(pattern: str, config: FilterConfig) -> LinePredicate:
    """DSL 文字列（レガシー記法および括弧付き論理式構文）を述語へコンパイルする。"""
    if not isinstance(pattern, str) or not pattern.strip():
        raise DslSyntaxError("パターンが空です。")
    trimmed = pattern.strip()
    if is_expression_syntax(trimmed):
        tokens = _tokenize_expression(trimmed)
        return _ExprParser(tokens, config).parse()
    return _compile_legacy(trimmed, config, 0)


# ========================================
# CLI 簡易オプション解析・条件合成
# ========================================


def parse_state_option(spec: str) -> frozenset[TaskState]:
    """--state のカンマ区切り指定（状態名・[ ] 形式・1 文字形式）を状態集合へ変換する。"""
    if not spec:
        raise CliUsageError("--state の値が空です。")
    parts = spec.split(",")
    states: set[TaskState] = set()
    for raw in parts:
        # 1 文字半角スペース " " はオープン状態として許可する
        if raw == " ":
            states.add(TaskState.OPEN)
            continue
        stripped = raw.strip()
        if stripped in STATE_NAME_TO_STATE:
            states.add(STATE_NAME_TO_STATE[stripped])
        elif stripped in STATE_BRACKET_TO_STATE:
            states.add(STATE_BRACKET_TO_STATE[stripped])
        elif stripped in STATE_CHAR_TO_STATE:
            states.add(STATE_CHAR_TO_STATE[stripped])
        else:
            raise CliUsageError(
                f"--state に無効な状態が指定されました: '{raw}'"
            )
    return frozenset(states)


def combine_predicates(
    predicates: list[LinePredicate],
    *,
    mode: CombineMode = CombineMode.AND,
    invert: bool = False,
) -> LinePredicate:
    """複数の述語を AND / OR 結合し、必要に応じて反転する。"""
    if not predicates:
        raise CliUsageError(
            "フィルタ条件が 1 つも指定されていません（全行出力は -p any-line を指定してください）。"
        )
    if len(predicates) == 1:
        combined = predicates[0]
    else:
        frozen = tuple(predicates)
        if mode == CombineMode.AND:
            combined = lambda doc, idx, ps=frozen: all(p(doc, idx) for p in ps)
        else:
            combined = lambda doc, idx, ps=frozen: any(p(doc, idx) for p in ps)

    if invert:
        return lambda doc, idx, p=combined: not p(doc, idx)
    return combined


def parse_today_option(raw: str | None) -> date:
    """--today YYYY-MM-DD を厳密に解析する（省略時はローカル現在日）。"""
    if raw is None:
        return date.today()
    parsed = parse_date_with_format(raw, DEFAULT_DATE_FORMAT)
    if parsed is None:
        raise CliUsageError(
            f"--today には実在する YYYY-MM-DD 形式の日付を指定してください: '{raw}'"
        )
    return parsed


def validate_week_start(week_start: int) -> int:
    """--week-start の 0..6 範囲および非 bool int を検証する。"""
    if not is_strict_int(week_start) or not (0 <= week_start <= 6):
        raise CliUsageError(
            f"--week-start には 0〜6 の整数を指定してください: '{week_start}'"
        )
    return week_start


# ========================================
# マッチ実行・表示コンテキスト計算
# ========================================


def match_document_lines(
    doc: ParsedDocument, predicate: LinePredicate
) -> list[int]:
    """文書内の全行へ述語を適用し、一致した 0 始まり行インデックスの昇順リストを返す。"""
    return [i for i in range(len(doc.lines)) if predicate(doc, i)]


def compute_display_lines(
    doc: ParsedDocument,
    matched_indices: list[int],
    *,
    context: DisplayContext = DisplayContext.HEADING_ONLY,
    multiline_mode: MultilineMode = MultilineMode.AUTO,
) -> list[int]:
    """マッチ行集合から表示コンテキストを適用した出力行インデックス昇順リストを構築する。"""
    if not matched_indices:
        return []

    show_multiline = (
        multiline_mode == MultilineMode.SHOW
        or (multiline_mode == MultilineMode.AUTO and context == DisplayContext.ALL)
    )

    display_set: set[int] = set(matched_indices)

    # 複数行コメント行の追加
    if show_multiline:
        for idx in matched_indices:
            rng = doc.lines[idx].multiline_comment_range
            if rng is not None:
                for k in range(rng[0], rng[1] + 1):
                    display_set.add(k)

    if context == DisplayContext.NONE:
        return sorted(display_set)

    # --context parents: マッチ行の祖先タスク行をルートまで辿って追加する
    if context == DisplayContext.PARENTS:
        for idx in matched_indices:
            parent_idx = doc.lines[idx].parent_task_idx
            while parent_idx is not None and parent_idx not in display_set:
                display_set.add(parent_idx)
                parent_idx = doc.lines[parent_idx].parent_task_idx

    # 親見出し行・Setext 下線行・見出し前後の区切り空行を追加
    added_headings: set[int] = set()
    for idx in matched_indices:
        for h_idx in doc.lines[idx].enclosing_headings:
            if h_idx in added_headings:
                continue
            added_headings.add(h_idx)
            heading = doc.headings[h_idx]
            display_set.add(heading.line_idx)
            if heading.underline_idx is not None:
                display_set.add(heading.underline_idx)
            # 見出し直前の区切り空行（line_idx は非負整数のため != 0 で先頭行を除外）
            if (
                heading.line_idx != 0
                and doc.lines[heading.line_idx - 1].kind == LineKind.EMPTY
            ):
                display_set.add(heading.line_idx - 1)
            # 見出し直後の区切り空行（Setext は下線の直後。包含マッチ行があるため範囲内が保証される）
            after_idx = (
                heading.underline_idx + 1
                if heading.underline_idx is not None
                else heading.line_idx + 1
            )
            if doc.lines[after_idx].kind == LineKind.EMPTY:
                display_set.add(after_idx)

    sorted_indices = sorted(display_set)

    # 先頭の非空出力行より前の余分な空行は付けない（マッチ行が必ず存在するため境界内で停止する）
    matched_set = set(matched_indices)
    start_pos = 0
    while (
        doc.lines[sorted_indices[start_pos]].kind == LineKind.EMPTY
        and sorted_indices[start_pos] not in matched_set
    ):
        start_pos += 1
    sorted_indices = sorted_indices[start_pos:]

    # 連続する空行を 1 行に圧縮（all モードでは複数行コメント等の空行をそのまま保持する）
    if context in (DisplayContext.HEADING_ONLY, DisplayContext.PARENTS):
        collapsed: list[int] = []
        prev_empty = False
        for idx in sorted_indices:
            is_empty = doc.lines[idx].kind == LineKind.EMPTY
            if is_empty and prev_empty:
                continue
            collapsed.append(idx)
            prev_empty = is_empty
        return collapsed

    return sorted_indices


def count_matches(
    doc: ParsedDocument,
    matched_indices: list[int],
    *,
    include_others: bool = False,
) -> int:
    """--count 用のマッチ件数を返す（既定ではタスク行のみ計上）。"""
    if include_others:
        return len(matched_indices)
    return sum(
        1 for idx in matched_indices if doc.lines[idx].kind == LineKind.TASK
    )


_STATE_DISPLAY_ORDER: tuple[tuple[TaskState, str], ...] = (
    (TaskState.OPEN, "open"),
    (TaskState.PROGRESS, "progress"),
    (TaskState.WAITING, "waiting"),
    (TaskState.DONE, "done"),
    (TaskState.CANCELLED, "cancelled"),
)


def validate_count_by(spec: str) -> tuple[str, str | None]:
    """--count-by 引数（state | person | tag:NAME）を検証して (mode, tag_lower) を返す。"""
    if spec == "state":
        return ("state", None)
    if spec == "person":
        return ("person", None)
    if spec.startswith("tag:"):
        clean = spec[4:].lstrip("#")
        if not clean or not _TAG_KEY_RE.match(clean):
            raise CliUsageError(
                f"--count-by に不正なタグ名が指定されました: '{spec}'"
            )
        return ("tag", clean.lower())
    raise CliUsageError(
        f"--count-by には state、person、または tag:NAME を指定してください: '{spec}'"
    )


def count_by_group(
    docs: Sequence[ParsedDocument],
    matched_per_doc: Sequence[list[int]],
    spec: str,
) -> list[tuple[str, int]]:
    """マッチ行を state / person / tag:NAME 別に集計し (key, count) リストを返す。"""
    mode, tag_lower = validate_count_by(spec)
    if mode == "state":
        counts: dict[TaskState, int] = {}
        for doc, matched in zip(docs, matched_per_doc):
            for idx in matched:
                info = doc.lines[idx]
                if info.state is not None:
                    counts[info.state] = counts.get(info.state, 0) + 1
        return [
            (label, counts[st])
            for st, label in _STATE_DISPLAY_ORDER
            if st in counts
        ]

    if mode == "person":
        p_counts: dict[str, int] = {}
        p_display: dict[str, str] = {}
        for doc, matched in zip(docs, matched_per_doc):
            for idx in matched:
                for person in doc.line_persons(idx):
                    key = person.lower()
                    if key not in p_display:
                        p_display[key] = person
                    p_counts[key] = p_counts.get(key, 0) + 1
        return sorted(
            ((p_display[k], cnt) for k, cnt in p_counts.items()),
            key=lambda item: (-item[1], item[0].lower()),
        )

    # mode == "tag"
    t_counts: dict[str, int] = {}
    for doc, matched in zip(docs, matched_per_doc):
        for idx in matched:
            for tname, tval in doc.line_tags(idx):
                if tname.lower() == tag_lower:
                    key = tval if tval is not None else "(none)"
                    t_counts[key] = t_counts.get(key, 0) + 1
    return sorted(t_counts.items(), key=lambda item: (-item[1], item[0]))


def format_output_lines(
    doc: ParsedDocument,
    display_indices: list[int],
    *,
    line_numbers: bool = False,
) -> str:
    """出力行インデックス列を LF 区切り文字列へ整形する。"""
    if not display_indices:
        return ""
    out_lines: list[str] = []
    for idx in display_indices:
        raw = doc.lines[idx].raw
        if line_numbers:
            out_lines.append(f"{idx + 1}:{raw}")
        else:
            out_lines.append(raw)
    return "\n".join(out_lines) + "\n"


# ============================================================================
# Section 5: Mover & Atomic File I/O
# 終了タスク抽出、O(N+E) 階層見出し挿入、原子的ファイル更新。
# ============================================================================


@dataclass(frozen=True)
class MovableEntry:
    """移動対象となる 1 エントリ（サブツリーまたは単一タスク行＋複数行コメント）。"""

    start_idx: int
    end_idx: int
    heading_path: tuple[tuple[int, str], ...]
    lines: tuple[str, ...]


@dataclass(frozen=True)
class MovePlan:
    """メモリ上で構築された移動計画。"""

    source_path: str
    done_path: str
    real_source_path: str
    real_done_path: str
    done_exists: bool
    entries: tuple[MovableEntry, ...]
    new_source_lines: tuple[str, ...]
    new_done_lines: tuple[str, ...]
    source_newline: str
    done_newline: str
    source_has_trailing_newline: bool = True
    source_has_bom: bool = False
    done_has_bom: bool = False
    source_stat_sig: tuple[int, int, int] | None = None
    done_stat_sig: tuple[int, int, int] | None = None
    skip_stats: SkipStats = SkipStats()
    deduplicated_count: int = 0


def validate_done_suffix(suffix: str) -> str:
    """--done-suffix の妥当性（空・パス区切り・..・NUL 禁止）を検証する。"""
    if not isinstance(suffix, str) or not suffix:
        raise CliUsageError("--done-suffix に空文字列は指定できません。")
    if "\x00" in suffix:
        raise CliUsageError("--done-suffix に NUL 文字は含められません。")
    if "/" in suffix or "\\" in suffix or ".." in suffix:
        raise CliUsageError(
            f"--done-suffix にパス区切り文字や '..' は含められません: '{suffix}'"
        )
    return suffix


def validate_after_days(after_days: int | None) -> int | None:
    """--after-days の妥当性（None または 0 以上の非 bool 整数）を検証する。"""
    if after_days is None:
        return None
    if not is_strict_int(after_days) or after_days < 0:
        raise CliUsageError(
            f"--after-days には 0 以上の整数を指定してください: '{after_days}'"
        )
    return after_days


def resolve_default_done_path(
    source_path: str, suffix: str = DEFAULT_DONE_SUFFIX
) -> str:
    """入力ファイルパスから既定の done ファイルパス (<stem><suffix><ext>) を生成する。"""
    validate_done_suffix(suffix)
    dir_name, base_name = os.path.split(source_path)
    stem, ext = os.path.splitext(base_name)
    done_name = f"{stem}{suffix}{ext}"
    return os.path.join(dir_name, done_name) if dir_name else done_name


def _is_writable_file(path: str) -> bool:
    """ファイルが書き込み可能か（モードビットと os.access の双方）を判定する。"""
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode):
        return False
    if (st.st_mode & 0o222) == 0:
        return False
    return os.access(path, os.W_OK)


def _is_readable_file(path: str) -> bool:
    """ファイルが読み込み可能か（モードビットと os.access の双方）を判定する。"""
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISREG(st.st_mode):
        return False
    if (st.st_mode & 0o444) == 0:
        return False
    return os.access(path, os.R_OK)


def _is_writable_dir(path: str) -> bool:
    """ディレクトリが書き込み可能か（モードビットと os.access の双方）を判定する。"""
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISDIR(st.st_mode):
        return False
    if (st.st_mode & 0o222) == 0:
        return False
    return os.access(path, os.W_OK | os.X_OK)


def validate_move_preconditions(
    source_path: str,
    done_path: str,
    *,
    done_suffix: str = DEFAULT_DONE_SUFFIX,
    allow_done_file: bool = False,
) -> tuple[str, str, bool]:
    """move-done の事前検証を行い、(real_source, real_done, done_exists) を返す。"""
    validate_done_suffix(done_suffix)
    if source_path == "-":
        raise CliUsageError("move-done では標準入力 '-' を指定できません。")
    if "\x00" in source_path or "\x00" in done_path:
        raise CliUsageError("ファイルパスに NUL 文字は含められません。")

    # 元ファイル検証
    if os.path.lexists(source_path) and not os.path.exists(source_path):
        raise MovePreconditionError(
            f"{source_path}: シンボリックリンクの参照先が存在しません。"
        )
    if not os.path.exists(source_path):
        raise MovePreconditionError(f"{source_path}: ファイルが存在しません。")

    real_source = os.path.realpath(source_path)
    if not os.path.isfile(real_source):
        raise MovePreconditionError(
            f"{source_path}: 通常ファイルではありません。"
        )
    if not _is_readable_file(real_source):
        raise MovePreconditionError(
            f"{source_path}: 読み込み権限がありません。"
        )
    if not _is_writable_file(real_source):
        raise MovePreconditionError(
            f"{source_path}: 書き込み権限がありません。"
        )
    source_parent = os.path.dirname(real_source) or "."
    if not _is_writable_dir(source_parent):
        raise MovePreconditionError(
            f"{source_path}: 親ディレクトリへの書き込み権限がありません。"
        )

    # done ファイル名ガード
    if not allow_done_file:
        stem, _ = os.path.splitext(os.path.basename(source_path))
        if stem.endswith(done_suffix):
            raise MovePreconditionError(
                f"{source_path}: 既に done ファイル名（接尾辞 '{done_suffix}'）です。",
                hint="実行する場合は --allow-done-file を指定してください。",
            )

    # done ファイル検証
    done_exists = False
    if os.path.lexists(done_path):
        if not os.path.exists(done_path):
            raise MovePreconditionError(
                f"{done_path}: シンボリックリンクの参照先が存在しません。"
            )
        real_done = os.path.realpath(done_path)
        if not os.path.isfile(real_done):
            raise MovePreconditionError(
                f"{done_path}: 通常ファイルではありません。"
            )
        if real_source == real_done or os.path.samefile(real_source, real_done):
            raise MovePreconditionError(
                f"{done_path}: 移動元と移動先が同一ファイルです。"
            )
        if not _is_readable_file(real_done) or not _is_writable_file(real_done):
            raise MovePreconditionError(
                f"{done_path}: 読み書き権限がありません。"
            )
        done_parent = os.path.dirname(real_done) or "."
        if not _is_writable_dir(done_parent):
            raise MovePreconditionError(
                f"{done_path}: 親ディレクトリへの書き込み権限がありません。"
            )
        done_exists = True
    else:
        abs_done = os.path.abspath(done_path)
        parent_dir = os.path.dirname(abs_done)
        if not os.path.exists(parent_dir):
            raise MovePreconditionError(
                f"{done_path}: 親ディレクトリが存在しません。"
            )
        real_parent = os.path.realpath(parent_dir)
        if not os.path.isdir(real_parent):
            raise MovePreconditionError(
                f"{done_path}: 親パスがディレクトリではありません。"
            )
        if not _is_writable_dir(real_parent):
            raise MovePreconditionError(
                f"{done_path}: 親ディレクトリへの書き込み権限がありません。"
            )
        real_done = os.path.join(real_parent, os.path.basename(abs_done))
        if real_source == real_done:
            raise MovePreconditionError(
                f"{done_path}: 移動元と移動先が同一ファイルです。"
            )

    return real_source, real_done, done_exists


def _find_subtree_end(doc: ParsedDocument, root_idx: int) -> int:
    """タスク行 root_idx のサブツリー末尾行インデックス（包括）を返す。"""
    root_indent = doc.lines[root_idx].indent
    end_idx = root_idx
    seen_blank = False
    n = len(doc.lines)
    j = root_idx + 1
    while j < n:
        info = doc.lines[j]
        # 複数行コメント内コードブロックは 0 文字空行や深いインデントも含め継続する
        if info.in_comment_fence:
            end_idx = j
            seen_blank = False
            j += 1
            continue
        if info.kind == LineKind.EMPTY:
            seen_blank = True
            j += 1
            continue
        if info.kind in (
            LineKind.CODE_BLOCK,
            LineKind.HEADING,
            LineKind.SETEXT_UNDERLINE,
        ):
            break
        if info.indent > root_indent:
            if seen_blank:
                # 仕様 3.4.2: 空行はその後にインデントが深いタスク行または /// 行が続く場合のみ含む
                if info.kind in (LineKind.TASK, LineKind.COMMENT):
                    end_idx = j
                    seen_blank = False
                    j += 1
                    continue
                break
            end_idx = j
            j += 1
            continue
        break
    return end_idx


def _find_line_unit_end(doc: ParsedDocument, task_idx: int) -> int:
    """単一タスク行とその直後の複数行コメント末尾インデックス（包括）を返す。"""
    rng = doc.lines[task_idx].multiline_comment_range
    if rng is not None:
        return rng[1]
    return task_idx


def _dedent_lines(raw_lines: list[str], strip_spaces: int) -> tuple[str, ...]:
    """先頭から最大 strip_spaces 個の半角スペースを除去して相対インデントを保持する。"""
    if not strip_spaces:
        return tuple(raw_lines)
    result: list[str] = []
    for line in raw_lines:
        removable = 0
        limit = min(strip_spaces, len(line))
        while removable < limit and line[removable] == " ":
            removable += 1
        result.append(line[removable:])
    return tuple(result)


def _check_range_after_days(
    doc: ParsedDocument,
    start_idx: int,
    end_idx: int,
    after_days: int,
    today: date,
    *,
    include_cancelled_without_done: bool = False,
) -> str | None:
    """範囲内の全タスクが after_days を満たすなら None、不成立なら理由 ('missing_done' / 'too_recent') を返す。"""
    for idx in range(start_idx, end_idx + 1):
        info = doc.lines[idx]
        if info.kind != LineKind.TASK:
            continue
        done_date = doc.line_done_date(idx)
        if done_date is None:
            if (
                include_cancelled_without_done
                and info.state == TaskState.CANCELLED
            ):
                continue
            return "missing_done"
        if (today - done_date).days < after_days:
            return "too_recent"
    return None


def _range_satisfies_after_days(
    doc: ParsedDocument,
    start_idx: int,
    end_idx: int,
    after_days: int,
    today: date,
    *,
    include_cancelled_without_done: bool = False,
) -> bool:
    """範囲内の全タスク行が #done を持ち、基準日から after_days 日以上前か判定する。"""
    return (
        _check_range_after_days(
            doc,
            start_idx,
            end_idx,
            after_days,
            today,
            include_cancelled_without_done=include_cancelled_without_done,
        )
        is None
    )


def _extract_movable_with_stats(
    doc: ParsedDocument,
    *,
    unit: MoveUnit = MoveUnit.SUBTREE,
    after_days: int | None = None,
    today: date | None = None,
    include_cancelled_without_done: bool = False,
) -> tuple[list[MovableEntry], SkipStats]:
    """移動対象エントリ一覧とスキップ理由別件数を返す（純粋ロジック）。"""
    validate_after_days(after_days)
    ref_today = today if today is not None else date.today()
    entries: list[MovableEntry] = []
    skipped_missing_done = 0
    skipped_too_recent = 0
    skipped_open_children = 0
    n = len(doc.lines)
    i = 0

    while i < n:
        info = doc.lines[i]
        if info.kind != LineKind.TASK or info.state not in FINISHED_STATES:
            i += 1
            continue

        if unit == MoveUnit.SUBTREE:
            if info.parent_task_idx is not None:
                i += 1
                continue
            end_idx = _find_subtree_end(doc, i)
            # サブツリー内の全タスクが完了または廃止であること
            all_finished = all(
                doc.lines[k].state in FINISHED_STATES
                for k in range(i, end_idx + 1)
                if doc.lines[k].kind == LineKind.TASK
            )
            if not all_finished:
                skipped_open_children += 1
                i = end_idx + 1
                continue
            if after_days is not None:
                reason = _check_range_after_days(
                    doc,
                    i,
                    end_idx,
                    after_days,
                    ref_today,
                    include_cancelled_without_done=include_cancelled_without_done,
                )
                if reason is not None:
                    if reason == "missing_done":
                        skipped_missing_done += 1
                    else:
                        skipped_too_recent += 1
                    i = end_idx + 1
                    continue
            raw_slice = [doc.lines[k].raw for k in range(i, end_idx + 1)]
            entries.append(
                MovableEntry(
                    start_idx=i,
                    end_idx=end_idx,
                    heading_path=doc.heading_path_for_line(i),
                    lines=_dedent_lines(raw_slice, info.indent),
                )
            )
            i = end_idx + 1
        else:
            end_idx = _find_line_unit_end(doc, i)
            if after_days is not None:
                reason = _check_range_after_days(
                    doc,
                    i,
                    i,
                    after_days,
                    ref_today,
                    include_cancelled_without_done=include_cancelled_without_done,
                )
                if reason is not None:
                    if reason == "missing_done":
                        skipped_missing_done += 1
                    else:
                        skipped_too_recent += 1
                    i = end_idx + 1
                    continue
            raw_slice = [doc.lines[k].raw for k in range(i, end_idx + 1)]
            entries.append(
                MovableEntry(
                    start_idx=i,
                    end_idx=end_idx,
                    heading_path=doc.heading_path_for_line(i),
                    lines=_dedent_lines(raw_slice, info.indent),
                )
            )
            i = end_idx + 1

    return entries, SkipStats(
        missing_done=skipped_missing_done,
        too_recent=skipped_too_recent,
        open_children=skipped_open_children,
    )


def extract_movable_entries(
    doc: ParsedDocument,
    *,
    unit: MoveUnit = MoveUnit.SUBTREE,
    after_days: int | None = None,
    today: date | None = None,
    include_cancelled_without_done: bool = False,
) -> list[MovableEntry]:
    """文書から移動条件を満たすエントリ一覧を抽出する（純粋ロジック）。"""
    entries, _ = _extract_movable_with_stats(
        doc,
        unit=unit,
        after_days=after_days,
        today=today,
        include_cancelled_without_done=include_cancelled_without_done,
    )
    return entries


def build_updated_source_lines(
    source_lines: list[str], entries: list[MovableEntry]
) -> list[str]:
    """移動対象エントリの範囲を除いた元ファイルの新しい行リストを構築する。

    削除によって隣接した連続空行の蓄積を防ぐため、削除箇所を跨いで連続した空行は 1 行に整える。
    """
    if not entries:
        return list(source_lines)
    removed: set[int] = set()
    for entry in entries:
        for idx in range(entry.start_idx, entry.end_idx + 1):
            removed.add(idx)

    result: list[str] = []
    skipped_since_last = False
    for idx, line in enumerate(source_lines):
        if idx in removed:
            skipped_since_last = True
            continue
        if (
            skipped_since_last
            and line.strip() == ""
            and result
            and result[-1].strip() == ""
        ):
            continue
        result.append(line)
        skipped_since_last = False
    return result


class _NewHeadingNode:
    """done ファイルへ新規追加する見出しサブツリーのノード（出現順保持）。"""

    __slots__ = ("level", "text", "lines", "children")

    def __init__(self, level: int, text: str) -> None:
        self.level = level
        self.text = text
        self.lines: list[str] = []
        self.children: dict[tuple[int, str], _NewHeadingNode] = {}


def _add_to_new_tree(
    roots: dict[tuple[int, str], _NewHeadingNode],
    rel_path: tuple[tuple[int, str], ...],
    entry_lines: list[str],
) -> None:
    """相対見出しパスを新規見出しツリーへ登録し、末端へエントリ行を追記する。"""
    current_map = roots
    node: _NewHeadingNode | None = None
    for lv, txt in rel_path:
        key = (lv, txt)
        node = current_map.get(key)
        if node is None:
            node = _NewHeadingNode(lv, txt)
            current_map[key] = node
        current_map = node.children
    assert node is not None
    node.lines.extend(entry_lines)


def _render_new_tree(
    roots: dict[tuple[int, str], _NewHeadingNode],
    *,
    leading_blank: bool,
    blank_after_heading: bool = False,
) -> list[str]:
    """新規見出しツリーを ATX 形式の行リストへ展開する。"""
    out: list[str] = []

    def _walk(node: _NewHeadingNode, is_first_top: bool) -> None:
        if out:
            if out[-1].strip() != "":
                out.append("")
        elif is_first_top and leading_blank:
            out.append("")
        out.append(f"{'#' * node.level} {node.text}")
        if node.lines:
            if blank_after_heading:
                out.append("")
            out.extend(node.lines)
        for child in node.children.values():
            _walk(child, False)

    for idx, root in enumerate(roots.values()):
        _walk(root, idx == 0)
    return out


def _detect_blank_after_heading_style(done_doc: ParsedDocument) -> bool:
    """既存 done ファイルで見出し直後に空行を置くスタイルが使われているか判定する。"""
    n = len(done_doc.lines)
    for h in done_doc.headings:
        if h.content_start < n and done_doc.lines[h.content_start].kind == LineKind.EMPTY:
            return True
    return False


def _trim_trailing_blank_pos(lines: list[str], limit_idx: int, min_idx: int) -> int:
    """挿入位置 limit_idx の直前にある空行をスキップした位置を返す（次の見出しとの空行を保持）。"""
    pos = limit_idx
    while pos > min_idx and lines[pos - 1].strip() == "":
        pos -= 1
    return pos


def _dedup_trailing_entries(
    existing_slice: list[str],
    entry_groups: list[list[str]],
) -> tuple[list[str], int]:
    """セクション末尾と完全一致する先頭連続エントリ群を重複として除外し、残り行と重複件数を返す。"""
    prefixes: list[list[str]] = []
    acc: list[str] = []
    for grp in entry_groups:
        acc = acc + grp
        prefixes.append(acc)

    ex_len = len(existing_slice)
    matched_k = 0
    for k in range(len(entry_groups), 0, -1):
        cand = prefixes[k - 1]
        c_len = len(cand)
        if c_len <= ex_len and existing_slice[ex_len - c_len :] == cand:
            matched_k = k
            break

    remaining: list[str] = []
    for grp in entry_groups[matched_k:]:
        remaining.extend(grp)
    return remaining, matched_k


def _flatten_entry_groups(entry_groups: list[list[str]]) -> list[str]:
    """エントリ行リスト群を単一の行リストへ平坦化する。"""
    out: list[str] = []
    for grp in entry_groups:
        out.extend(grp)
    return out


def _build_updated_done_lines_with_dedup(
    done_lines: list[str],
    entries: list[MovableEntry],
    *,
    date_format: str = DEFAULT_DATE_FORMAT,
    dedup: bool = False,
) -> tuple[list[str], int]:
    """移動対象エントリを反映した done 行リストと、dedup 有効時に重複スキップした件数を返す。"""
    if not entries:
        return list(done_lines), 0

    done_doc = parse_document(done_lines, date_format=date_format)
    blank_after_heading = _detect_blank_after_heading_style(done_doc)
    # 同一見出しパスが重複する場合は最初に出現した見出しを採用する
    path_to_heading: dict[tuple[tuple[int, str], ...], HeadingInfo] = {}
    for heading in done_doc.headings:
        if heading.path not in path_to_heading:
            path_to_heading[heading.path] = heading

    direct_groups: dict[int, list[list[str]]] = {}
    sub_trees: dict[int, dict[tuple[int, str], _NewHeadingNode]] = {}
    new_root_tree: dict[tuple[int, str], _NewHeadingNode] = {}
    headless_groups: list[list[str]] = []

    for entry in entries:
        target_path = entry.heading_path
        entry_lines = list(entry.lines)
        if not target_path:
            headless_groups.append(entry_lines)
            continue

        matched_heading: HeadingInfo | None = None
        matched_len = 0
        for prefix_len in range(len(target_path), 0, -1):
            candidate = path_to_heading.get(target_path[:prefix_len])
            if candidate is not None:
                matched_heading = candidate
                matched_len = prefix_len
                break

        if matched_heading is not None and matched_len == len(target_path):
            direct_groups.setdefault(matched_heading.index, []).append(entry_lines)
        elif matched_heading is not None:
            tree = sub_trees.setdefault(matched_heading.index, {})
            _add_to_new_tree(tree, target_path[matched_len:], entry_lines)
        else:
            _add_to_new_tree(new_root_tree, target_path, entry_lines)

    # 挿入位置ごとに挿入イベントを登録:
    # kind -1: 見出しなし領域への挿入（最初の見出し直前）
    # kind  0: direct_inserts（内側優先）
    # kind  1: sub_trees（内側優先）
    pos_events: dict[int, list[tuple[int, int, list[str] | dict[tuple[int, str], _NewHeadingNode]]]] = {}
    dedup_count = 0

    trailing_headless: list[str] = []
    if headless_groups:
        if done_doc.headings:
            first_h_line = done_doc.headings[0].line_idx
            h_pos = _trim_trailing_blank_pos(
                done_lines, first_h_line, done_doc.front_matter_lines
            )
            if dedup:
                existing_headless = done_lines[done_doc.front_matter_lines : h_pos]
                headless_lines, skipped = _dedup_trailing_entries(
                    existing_headless, headless_groups
                )
                dedup_count += skipped
            else:
                headless_lines = _flatten_entry_groups(headless_groups)
            if headless_lines:
                pos_events.setdefault(h_pos, []).append((-1, 0, headless_lines))
        else:
            if dedup:
                h_end = _trim_trailing_blank_pos(
                    done_lines, len(done_lines), done_doc.front_matter_lines
                )
                existing_headless = done_lines[done_doc.front_matter_lines : h_end]
                headless_lines, skipped = _dedup_trailing_entries(
                    existing_headless, headless_groups
                )
                dedup_count += skipped
            else:
                headless_lines = _flatten_entry_groups(headless_groups)
            trailing_headless = headless_lines

    for h_idx, groups in direct_groups.items():
        h = done_doc.headings[h_idx]
        pos = _trim_trailing_blank_pos(
            done_lines, h.direct_end + 1, h.content_start
        )
        if dedup:
            existing_section = done_lines[h.content_start : pos]
            lines_to_add, skipped = _dedup_trailing_entries(existing_section, groups)
            dedup_count += skipped
        else:
            lines_to_add = _flatten_entry_groups(groups)
        if lines_to_add:
            pos_events.setdefault(pos, []).append((0, -h_idx, lines_to_add))

    for h_idx, tree in sub_trees.items():
        h = done_doc.headings[h_idx]
        pos = _trim_trailing_blank_pos(
            done_lines, h.section_end + 1, h.content_start
        )
        pos_events.setdefault(pos, []).append((1, -h_idx, tree))

    result: list[str] = []
    n = len(done_lines)

    def _flush_pos(pos: int) -> None:
        events = pos_events.get(pos)
        if not events:
            return
        events.sort(key=lambda item: (item[0], item[1]))
        for kind, _order, payload in events:
            if kind == -1:
                result.extend(payload)  # type: ignore[arg-type]
                # pos は最初の見出し行以下のため必ず範囲内。次行が非空（見出し）なら区切り空行を挟む
                if done_lines[pos].strip() != "":
                    result.append("")
            elif kind == 0:
                result.extend(payload)  # type: ignore[arg-type]
            else:
                # 親見出し行が必ず既に出力済みのため result は非空
                need_blank = result[-1].strip() != ""
                result.extend(
                    _render_new_tree(
                        payload,  # type: ignore[arg-type]
                        leading_blank=need_blank,
                        blank_after_heading=blank_after_heading,
                    )
                )

    for idx in range(n):
        _flush_pos(idx)
        result.append(done_lines[idx])
    _flush_pos(n)

    # 既存 done に見出しがない場合、見出しなしタスクは新規見出しより前（見出しなし領域）に置く
    if trailing_headless:
        result.extend(trailing_headless)

    if new_root_tree:
        need_blank = bool(result) and result[-1].strip() != ""
        result.extend(
            _render_new_tree(
                new_root_tree,
                leading_blank=need_blank,
                blank_after_heading=blank_after_heading,
            )
        )

    return result, dedup_count


def build_updated_done_lines(
    done_lines: list[str],
    entries: list[MovableEntry],
    *,
    date_format: str = DEFAULT_DATE_FORMAT,
    dedup: bool = False,
) -> list[str]:
    """移動対象エントリをすべて反映した done ファイルの新しい行リストを O(N + E) で構築する。"""
    updated, _ = _build_updated_done_lines_with_dedup(
        done_lines, entries, date_format=date_format, dedup=dedup
    )
    return updated


def serialize_lines(
    lines: tuple[str, ...] | list[str],
    newline: str,
    *,
    trailing_newline: bool = True,
    has_bom: bool = False,
) -> bytes:
    """行リストを指定改行コードの UTF-8 バイト列へ変換する。"""
    prefix = b"\xef\xbb\xbf" if has_bom else b""
    if not lines:
        return prefix
    body = newline.join(lines) + (newline if trailing_newline else "")
    return prefix + body.encode("utf-8")


def _file_stat_sig(path: str) -> tuple[int, int, int] | None:
    """同時編集検知用のファイル指紋 (st_mtime_ns, st_size, st_ino) を返す。"""
    try:
        st = os.stat(path)
    except OSError:
        return None
    return (st.st_mtime_ns, st.st_size, st.st_ino)


def _current_umask() -> int:
    """現在のプロセス umask 値を取得する。"""
    u = os.umask(0o022)
    os.umask(u)
    return u


def atomic_write_bytes(real_path: str, data: bytes) -> None:
    """実体ファイルと同一ディレクトリへ一時ファイルを作成し fsync + os.replace で原子的に置換する。"""
    dir_path = os.path.dirname(real_path) or "."
    target_mode: int
    if os.path.exists(real_path):
        try:
            target_mode = stat.S_IMODE(os.stat(real_path).st_mode)
        except OSError:
            target_mode = 0o666 & ~_current_umask()
    else:
        target_mode = 0o666 & ~_current_umask()

    tmp_path: str | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            dir=dir_path,
            prefix=".altodo_tmp_",
            delete=False,
        ) as fp:
            tmp_path = fp.name
            fp.write(data)
            fp.flush()
            os.fsync(fp.fileno())
        os.chmod(tmp_path, target_mode)
        os.replace(tmp_path, real_path)
        tmp_path = None
    except OSError as exc:
        raise FileOperationError(
            f"{real_path}: ファイルの書き込みに失敗しました ({exc.strerror or exc})。"
        ) from exc
    finally:
        if tmp_path is not None:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass


def plan_move_done(
    source_path: str,
    *,
    done_file: str | None = None,
    done_suffix: str = DEFAULT_DONE_SUFFIX,
    unit: MoveUnit = MoveUnit.SUBTREE,
    after_days: int | None = None,
    date_format: str = DEFAULT_DATE_FORMAT,
    today: date | None = None,
    allow_done_file: bool = False,
    include_cancelled_without_done: bool = False,
    dedup: bool = False,
) -> MovePlan:
    """事前検証とメモリ上の移動計画構築を実行する（ファイル書き込みは行わない）。"""
    validate_date_format(date_format)
    validate_done_suffix(done_suffix)
    validate_after_days(after_days)

    done_path = (
        done_file
        if done_file is not None
        else resolve_default_done_path(source_path, done_suffix)
    )
    real_source, real_done, done_exists = validate_move_preconditions(
        source_path,
        done_path,
        done_suffix=done_suffix,
        allow_done_file=allow_done_file,
    )

    source_sig = _file_stat_sig(real_source)
    done_sig = _file_stat_sig(real_done) if done_exists else None

    src_lines, src_nl, src_trailing, src_bom = _read_altodo_file_with_bom(
        real_source
    )
    src_doc = parse_document(
        src_lines,
        newline=src_nl,
        has_trailing_newline=src_trailing,
        date_format=date_format,
        has_bom=src_bom,
    )
    entries, skip_stats = _extract_movable_with_stats(
        src_doc,
        unit=unit,
        after_days=after_days,
        today=today,
        include_cancelled_without_done=include_cancelled_without_done,
    )

    if not entries:
        return MovePlan(
            source_path=source_path,
            done_path=done_path,
            real_source_path=real_source,
            real_done_path=real_done,
            done_exists=done_exists,
            entries=(),
            new_source_lines=tuple(src_lines),
            new_done_lines=(),
            source_newline=src_nl,
            done_newline=src_nl,
            source_has_trailing_newline=src_trailing,
            source_has_bom=src_bom,
            done_has_bom=src_bom,
            source_stat_sig=source_sig,
            done_stat_sig=done_sig,
            skip_stats=skip_stats,
        )

    if done_exists:
        done_lines, done_nl, _, done_bom = _read_altodo_file_with_bom(real_done)
    else:
        # 新規 done ファイルは元ファイルの改行コードおよび BOM を引き継ぐ
        done_lines, done_nl, done_bom = [], src_nl, src_bom

    new_done_lines, dedup_count = _build_updated_done_lines_with_dedup(
        done_lines, entries, date_format=date_format, dedup=dedup
    )
    new_source_lines = build_updated_source_lines(src_lines, entries)

    return MovePlan(
        source_path=source_path,
        done_path=done_path,
        real_source_path=real_source,
        real_done_path=real_done,
        done_exists=done_exists,
        entries=tuple(entries),
        new_source_lines=tuple(new_source_lines),
        new_done_lines=tuple(new_done_lines),
        source_newline=src_nl,
        done_newline=done_nl,
        source_has_trailing_newline=src_trailing,
        source_has_bom=src_bom,
        done_has_bom=done_bom,
        source_stat_sig=source_sig,
        done_stat_sig=done_sig,
        skip_stats=skip_stats,
        deduplicated_count=dedup_count,
    )


def execute_move_done(
    plan: MovePlan, *, dry_run: bool = False
) -> int:
    """MovePlan に従って done ファイル → 元ファイルの順で原子的に更新し、移動件数を返す。"""
    count = len(plan.entries)
    if count == 0 or dry_run:
        return count

    # 同時編集検知: 読み込み後に元ファイルまたは done ファイルが外部変更されていれば中止
    if plan.source_stat_sig is not None:
        current_src_sig = _file_stat_sig(plan.real_source_path)
        if current_src_sig != plan.source_stat_sig:
            raise FileOperationError(
                f"{plan.source_path}: 読み込み後に外部から変更されたため移動を中止しました。",
                hint="編集を保存し終えてから再実行してください。",
            )
    if plan.done_exists and plan.done_stat_sig is not None:
        current_done_sig = _file_stat_sig(plan.real_done_path)
        if current_done_sig != plan.done_stat_sig:
            raise FileOperationError(
                f"{plan.done_path}: 読み込み後に外部から変更されたため移動を中止しました。",
                hint="done ファイルの編集が完了してから再実行してください。",
            )

    done_bytes = serialize_lines(
        plan.new_done_lines,
        plan.done_newline,
        trailing_newline=True,
        has_bom=plan.done_has_bom,
    )
    source_bytes = serialize_lines(
        plan.new_source_lines,
        plan.source_newline,
        trailing_newline=plan.source_has_trailing_newline,
        has_bom=plan.source_has_bom,
    )

    # ステップ 3: done ファイル更新（全件が done 末尾に既存の場合は再書き込みを省略）
    done_written = False
    if not (plan.done_exists and plan.deduplicated_count == count):
        atomic_write_bytes(plan.real_done_path, done_bytes)
        done_written = True

    # ステップ 4: 元ファイル更新（失敗時は done 更新済み・元未更新を終了コード 3 で明示通知）
    try:
        atomic_write_bytes(plan.real_source_path, source_bytes)
    except FileOperationError as exc:
        if done_written:
            raise PartialMoveError(
                f"{plan.source_path}: done ファイル ({plan.done_path}) は更新済みですが、"
                f"元ファイルの更新に失敗しました ({exc.message})",
                hint="タスク消失防止のため done ファイルは保持されています。"
                "--dedup を付けて再実行すると重複追記を回避して元ファイルから削除できます。",
                source_path=plan.source_path,
                done_path=plan.done_path,
            ) from exc
        raise FileOperationError(
            f"{plan.source_path}: 元ファイルの更新に失敗しました ({exc.message})"
        ) from exc

    return count


# ============================================================================
# Section 6: Lint & CLI Entrypoint
# 構文・整合性チェック (lint)、argparse 引数解析、サブコマンド実行、main()。
# ============================================================================


_SUSPECT_UPPER_TASK_RE = re.compile(r"^[ ]*\[[XAW]\](?: |$)")
_SUSPECT_NOSPACE_TASK_RE = re.compile(r"^[ ]*\[[x@w~ ]\][^( \t]")
_SUSPECT_TAB_TASK_RE = re.compile(r"^[ ]*\t+[ ]*(?:\[[x@w~ ]\]|///)")
_EMPTY_ID_TAG_RE = re.compile(r'(?:^|[ \t])#id:(?:"")?(?=$|[ \t])', re.IGNORECASE)
_AMBIGUOUS_SPACE_PAT_RE = re.compile(
    r"\s+(?:and|or)\s+(?:not\s+)?(?:"
    + "|".join(f"{p}:" for p in sorted(ARG_PATTERNS, key=len, reverse=True))
    + "|(?:"
    + "|".join(sorted(SIMPLE_PATTERNS, key=len, reverse=True))
    + r")(?=$|\s|\)))"
)


def validate_lint_ignore_codes(raw_codes: Sequence[str]) -> frozenset[str]:
    """lint --ignore 引数（複数・カンマ区切り可）を検証してコード集合へ正規化する。"""
    result: set[str] = set()
    for item in raw_codes:
        for part in item.split(","):
            code = part.strip()
            if not code:
                raise CliUsageError("--ignore に空のコードは指定できません。")
            if code not in LINT_CODES:
                valid = ", ".join(sorted(LINT_CODES))
                raise CliUsageError(
                    f"--ignore に未知の検査コード '{code}' が指定されました。"
                    f"有効なコード: {valid}"
                )
            result.add(code)
    return frozenset(result)


def validate_lint_rules(rules: LintRules) -> re.Pattern[str] | None:
    """LintRules の閾値・列挙値・ID 正規表現を検証し、コンパイル済み ID 正規表現を返す。"""
    if rules.max_depth is not None:
        if not is_strict_int(rules.max_depth) or rules.max_depth < 0:
            raise CliUsageError(
                f"--max-depth は 0 以上の整数で指定してください: {rules.max_depth!r}"
            )
    if rules.max_line_length is not None:
        if not is_strict_int(rules.max_line_length) or rules.max_line_length < 1:
            raise CliUsageError(
                f"--max-line-length は 1 以上の整数で指定してください: {rules.max_line_length!r}"
            )
    if rules.max_roots_per_heading is not None:
        if (
            not is_strict_int(rules.max_roots_per_heading)
            or rules.max_roots_per_heading < 1
        ):
            raise CliUsageError(
                "--max-roots-per-heading は 1 以上の整数で指定してください: "
                f"{rules.max_roots_per_heading!r}"
            )
    if rules.require_id is not None and rules.require_id not in ("roots", "all"):
        raise CliUsageError(
            f"--require-id には roots または all を指定してください: '{rules.require_id}'"
        )
    if rules.id_pattern is not None:
        if not rules.id_pattern:
            raise CliUsageError("--id-pattern に空の正規表現は指定できません。")
        try:
            return re.compile(rules.id_pattern)
        except re.error as exc:
            raise CliUsageError(
                f"--id-pattern の正規表現が不正です: '{rules.id_pattern}' ({exc})"
            ) from exc
    return None


def _find_scc_map(graph: dict[str, set[str]]) -> dict[str, int]:
    """有向グラフの強連結成分（SCC）番号を反復版 Tarjan 法で O(V + E) 計算する。"""
    index_counter = 0
    indices: dict[str, int] = {}
    lowlink: dict[str, int] = {}
    on_stack: set[str] = set()
    tarjan_stack: list[str] = []
    comp_id: dict[str, int] = {}
    comp_counter = 0

    for root in graph:
        if root in indices:
            continue
        call_stack: list[tuple[str, list[str], int]] = [
            (root, list(graph.get(root, ())), 0)
        ]
        indices[root] = lowlink[root] = index_counter
        index_counter += 1
        tarjan_stack.append(root)
        on_stack.add(root)

        while call_stack:
            v, neighbors, pos = call_stack[-1]
            if pos < len(neighbors):
                call_stack[-1] = (v, neighbors, pos + 1)
                w = neighbors[pos]
                if w not in indices:
                    indices[w] = lowlink[w] = index_counter
                    index_counter += 1
                    tarjan_stack.append(w)
                    on_stack.add(w)
                    call_stack.append((w, list(graph.get(w, ())), 0))
                elif w in on_stack:
                    lowlink[v] = min(lowlink[v], indices[w])
            else:
                call_stack.pop()
                if lowlink[v] == indices[v]:
                    while True:
                        w = tarjan_stack.pop()
                        on_stack.remove(w)
                        comp_id[w] = comp_counter
                        if w == v:
                            break
                    comp_counter += 1
                if call_stack:
                    parent = call_stack[-1][0]
                    lowlink[parent] = min(lowlink[parent], lowlink[v])

    return comp_id


def _collect_doc_id_and_dep_info(
    doc: ParsedDocument,
) -> tuple[list[tuple[int, str]], list[tuple[int, str, list[str]]]]:
    """文書内の #id 定義一覧と、各行の (line_no, dep_id, row_ids) を抽出する。"""
    id_defs: list[tuple[int, str]] = []
    dep_refs: list[tuple[int, str, list[str]]] = []
    for info in doc.lines:
        if info.kind not in (LineKind.TASK, LineKind.COMMENT):
            continue
        ln = info.line_idx + 1
        tags = doc.line_tags(info.line_idx)
        row_ids: list[str] = []
        row_deps: list[str] = []
        for name, val in tags:
            nl = name.lower()
            if nl == "id" and val:
                id_defs.append((ln, val))
                row_ids.append(val)
            elif nl == "dep" and val:
                row_deps.append(val)
        for dep_id in row_deps:
            dep_refs.append((ln, dep_id, row_ids))
    return id_defs, dep_refs


def _lint_local_checks(
    doc: ParsedDocument,
    *,
    rules: LintRules | None = None,
    id_regex: re.Pattern[str] | None = None,
) -> list[LintIssue]:
    """単一文書内で完結する構文・日付・フラグ・規約検査を実行する。"""
    issues: list[LintIssue] = []

    if doc.unclosed_top_fence_idx is not None:
        issues.append(
            LintIssue(
                line_no=doc.unclosed_top_fence_idx + 1,
                code="unclosed-code-fence",
                message="トップレベルのコードフェンスが閉じられていません。",
            )
        )
    for cf_idx in doc.unclosed_comment_fences:
        issues.append(
            LintIssue(
                line_no=cf_idx + 1,
                code="unclosed-comment-fence",
                message="複数行コメント内のコードフェンスが閉じられていません。",
            )
        )

    parents_with_child: set[int] = {
        info.parent_task_idx
        for info in doc.lines
        if info.kind == LineKind.TASK and info.parent_task_idx is not None
    }
    start_re, due_re, date_order = _get_date_extract_regexes(doc.date_format)
    roots_per_heading: dict[int | None, int] = {}
    first_headless_overflow_ln: int | None = None

    for info in doc.lines:
        ln = info.line_idx + 1
        if (
            rules is not None
            and rules.max_line_length is not None
            and len(info.raw) > rules.max_line_length
        ):
            issues.append(
                LintIssue(
                    line_no=ln,
                    code="line-too-long",
                    message=f"行長 {len(info.raw)} 文字が上限 {rules.max_line_length} を超えています。",
                )
            )
        if info.kind in (LineKind.TASK, LineKind.COMMENT):
            if info.indent % INDENT_SIZE != 0:
                issues.append(
                    LintIssue(
                        line_no=ln,
                        code="invalid-indent",
                        message=f"インデント幅 {info.indent} が 4 の倍数ではありません。",
                    )
                )
            masked_raw = doc._masked_raw(info.line_idx)
            has_empty_id = bool(_EMPTY_ID_TAG_RE.search(masked_raw))
            if has_empty_id:
                issues.append(
                    LintIssue(
                        line_no=ln,
                        code="empty-id",
                        message="#id タグの値が空です。",
                    )
                )

            # 存在しない暦日チェック（開始日・期日）
            for match in start_re.finditer(masked_raw):
                if _groups_to_date(match.groups(), date_order) is None:
                    issues.append(
                        LintIssue(
                            line_no=ln,
                            code="invalid-date",
                            message="開始日に存在しない日付が指定されています。",
                        )
                    )
            for match in due_re.finditer(masked_raw):
                if _groups_to_date(match.groups(), date_order) is None:
                    issues.append(
                        LintIssue(
                            line_no=ln,
                            code="invalid-date",
                            message="期日に存在しない日付が指定されています。",
                        )
                    )

            tags = doc.line_tags(info.line_idx)
            done_tag_count = 0
            has_seq_tasks = False
            has_valid_id = False
            for name, val in tags:
                nl = name.lower()
                if nl == "done" and val is not None:
                    done_tag_count += 1
                elif nl == "seq-tasks" and val is None:
                    has_seq_tasks = True
                elif nl == "id" and val:
                    has_valid_id = True
                    if id_regex is not None and id_regex.fullmatch(val) is None:
                        issues.append(
                            LintIssue(
                                line_no=ln,
                                code="invalid-id-format",
                                message=f"#id:{val} が指定パターンに一致しません。",
                            )
                        )
                elif nl in ("group-due", "group-start") and val is not None:
                    if parse_date_with_format(val, doc.date_format) is None:
                        issues.append(
                            LintIssue(
                                line_no=ln,
                                code="invalid-date",
                                message=f"#{name}:{val} に有効な日付が指定されていません。",
                            )
                        )

            if done_tag_count > 1:
                issues.append(
                    LintIssue(
                        line_no=ln,
                        code="duplicate-done-tag",
                        message="同一行に #done タグが複数付いています。",
                    )
                )

            if info.kind == LineKind.TASK:
                if rules is not None:
                    if rules.max_depth is not None:
                        depth = info.indent // INDENT_SIZE
                        if depth > rules.max_depth:
                            issues.append(
                                LintIssue(
                                    line_no=ln,
                                    code="max-depth-exceeded",
                                    message=f"ネスト深さ {depth} が上限 {rules.max_depth} を超えています。",
                                )
                            )
                    if (
                        rules.require_id is not None
                        and not has_valid_id
                        and not has_empty_id
                    ):
                        if rules.require_id == "all" or info.indent == 0:
                            issues.append(
                                LintIssue(
                                    line_no=ln,
                                    code="missing-id",
                                    message="必須の #id タグが付いていません。",
                                )
                            )
                    if rules.max_roots_per_heading is not None and info.indent == 0:
                        h_key: int | None = (
                            info.enclosing_headings[-1]
                            if info.enclosing_headings
                            else None
                        )
                        new_cnt = roots_per_heading.get(h_key, 0) + 1
                        roots_per_heading[h_key] = new_cnt
                        if (
                            h_key is None
                            and new_cnt > rules.max_roots_per_heading
                            and first_headless_overflow_ln is None
                        ):
                            first_headless_overflow_ln = ln

                if has_seq_tasks and info.line_idx not in parents_with_child:
                    issues.append(
                        LintIssue(
                            line_no=ln,
                            code="empty-seq-tasks",
                            message="#seq-tasks が付いていますが子タスクがありません。",
                        )
                    )
                done_val = extract_done_tag_value(tags)
                if info.state == TaskState.DONE:
                    if done_val is None or doc.line_done_date(info.line_idx) is None:
                        issues.append(
                            LintIssue(
                                line_no=ln,
                                code="done-missing-timestamp",
                                message="完了タスクに有効な #done タイムスタンプがありません。",
                            )
                        )
                elif info.state == TaskState.CANCELLED:
                    if done_val is None or doc.line_done_date(info.line_idx) is None:
                        issues.append(
                            LintIssue(
                                line_no=ln,
                                code="cancelled-missing-timestamp",
                                message="廃止タスクに有効な #done タイムスタンプがありません。",
                            )
                        )
                elif done_val is not None:
                    issues.append(
                        LintIssue(
                            line_no=ln,
                            code="open-with-done-tag",
                            message="未完了タスクに #done タグが付いています。",
                        )
                    )
        elif info.kind == LineKind.OTHER:
            if info.line_idx < doc.front_matter_lines:
                continue
            if _SUSPECT_TAB_TASK_RE.match(info.raw):
                issues.append(
                    LintIssue(
                        line_no=ln,
                        code="invalid-task-syntax",
                        message="タブインデントはタスク行・/// 行として認識されません。",
                    )
                )
            elif _SUSPECT_UPPER_TASK_RE.match(info.raw):
                issues.append(
                    LintIssue(
                        line_no=ln,
                        code="invalid-task-syntax",
                        message="タスク状態文字は小文字のみ有効です。",
                    )
                )
            elif _SUSPECT_NOSPACE_TASK_RE.match(info.raw):
                issues.append(
                    LintIssue(
                        line_no=ln,
                        code="invalid-task-syntax",
                        message="状態マーク直後に半角スペースがありません。",
                    )
                )

    if rules is not None and rules.max_roots_per_heading is not None:
        limit = rules.max_roots_per_heading
        for h_key, cnt in roots_per_heading.items():
            if cnt > limit:
                report_ln = (
                    doc.headings[h_key].line_idx + 1
                    if h_key is not None
                    else first_headless_overflow_ln
                )
                assert report_ln is not None
                issues.append(
                    LintIssue(
                        line_no=report_ln,
                        code="too-many-roots-per-heading",
                        message=f"見出し配下のルートタスク数 {cnt} が上限 {limit} を超えています。",
                    )
                )

    return issues


def lint_documents(
    docs: Sequence[tuple[str, ParsedDocument]],
    *,
    ref_docs: Sequence[tuple[str, ParsedDocument]] = (),
    ignore_codes: Collection[str] = (),
    rules: LintRules | None = None,
) -> list[tuple[str, LintIssue]]:
    """複数文書を 1 つの共有 ID 名前空間として検査する（ref_docs は参照解決専用）。"""
    ignored = frozenset(ignore_codes)
    id_regex = validate_lint_rules(rules) if rules is not None else None
    # 共有 ID テーブルと依存グラフを構築（検査対象 → 参照専用の順で先行定義を記録）
    seen_target_ids: dict[str, tuple[str, int]] = {}
    ref_ids: dict[str, tuple[str, int]] = {}
    dep_graph: dict[str, set[str]] = {}

    for ref_label, ref_doc in ref_docs:
        id_defs, dep_refs = _collect_doc_id_and_dep_info(ref_doc)
        for ln, val in id_defs:
            ref_ids.setdefault(val, (ref_label, ln))
        for _ln, dep_id, row_ids in dep_refs:
            for src_id in row_ids:
                dep_graph.setdefault(src_id, set()).add(dep_id)

    per_doc_info: list[
        tuple[str, ParsedDocument, list[tuple[int, str]], list[tuple[int, str, list[str]]]]
    ] = []
    per_doc_issues: list[tuple[str, list[LintIssue]]] = []

    for label, doc in docs:
        local_issues = _lint_local_checks(doc, rules=rules, id_regex=id_regex)
        id_defs, dep_refs = _collect_doc_id_and_dep_info(doc)
        for ln, val in id_defs:
            if val in seen_target_ids:
                prev_label, prev_ln = seen_target_ids[val]
                if prev_label == label:
                    msg = f"#id:{val} が {prev_ln} 行目と重複しています。"
                else:
                    msg = f"#id:{val} が {prev_label}:{prev_ln} と重複しています。"
                local_issues.append(
                    LintIssue(line_no=ln, code="duplicate-id", message=msg)
                )
            elif val in ref_ids:
                ref_label, ref_ln = ref_ids[val]
                local_issues.append(
                    LintIssue(
                        line_no=ln,
                        code="duplicate-id",
                        message=f"#id:{val} が参照ファイル {ref_label}:{ref_ln} と重複しています。",
                    )
                )
            else:
                seen_target_ids[val] = (label, ln)
        for _ln, dep_id, row_ids in dep_refs:
            for src_id in row_ids:
                dep_graph.setdefault(src_id, set()).add(dep_id)
        per_doc_info.append((label, doc, id_defs, dep_refs))
        per_doc_issues.append((label, local_issues))

    all_ids: set[str] = set(seen_target_ids) | set(ref_ids)
    scc_map = _find_scc_map(dep_graph)
    results: list[tuple[str, LintIssue]] = []

    for (label, _doc, _id_defs, dep_refs), (_lbl, issues) in zip(
        per_doc_info, per_doc_issues
    ):
        for dep_ln, dep_id, row_ids in dep_refs:
            if dep_id not in all_ids:
                issues.append(
                    LintIssue(
                        line_no=dep_ln,
                        code="dangling-dep",
                        message=f"#dep:{dep_id} の参照先 #id が存在しません。",
                    )
                )
            else:
                for src_id in row_ids:
                    if scc_map[dep_id] == scc_map[src_id]:
                        issues.append(
                            LintIssue(
                                line_no=dep_ln,
                                code="circular-dep",
                                message=f"#id:{src_id} と #dep:{dep_id} の間に循環依存があります。",
                            )
                        )
                        break

        filtered = [item for item in issues if item.code not in ignored]
        filtered.sort(key=lambda item: (item.line_no, item.code))
        for item in filtered:
            results.append((label, item))

    return results


def lint_document(
    doc: ParsedDocument,
    *,
    ignore_codes: Collection[str] = (),
    rules: LintRules | None = None,
) -> list[LintIssue]:
    """単一 ParsedDocument の構文・整合性の問題を検出する。"""
    return [
        issue
        for _label, issue in lint_documents(
            [("<doc>", doc)], ignore_codes=ignore_codes, rules=rules
        )
    ]


def _warn_if_ambiguous_space_pattern(pattern: str) -> None:
    """SPACE_ARG_PATTERN で未クォート引数に論理演算子と既知パターンが続く場合に警告する。"""
    trimmed = pattern.strip()
    if is_expression_syntax(trimmed) or ":" not in trimmed:
        return
    head, arg = trimmed.split(":", 1)
    if head in SPACE_ARG_PATTERNS and not arg.startswith('"'):
        if _AMBIGUOUS_SPACE_PAT_RE.search(arg):
            sys.stderr.write(
                f"warning: '{trimmed}' は単一の {head}: パターンとして解釈されました。"
                f'論理式にする場合は {head}:"..." のように引数を引用符で囲んでください。\n'
            )


class _StrictArgumentParser(argparse.ArgumentParser):
    """引数エラー時に sys.exit ではなく CliUsageError を送出するパーサ。"""

    def error(self, message: str) -> NoReturn:
        raise CliUsageError(message)


def _parse_non_neg_int_arg(raw: str) -> int:
    """CLI オプションの 0 以上 ASCII 整数を厳密解析する。"""
    if not raw.isascii() or not raw.isdigit():
        raise CliUsageError(f"0 以上の整数を指定してください: '{raw}'")
    return int(raw)


def _parse_week_start_arg(raw: str) -> int:
    """--week-start の 0〜6 整数を厳密解析する。"""
    val = _parse_non_neg_int_arg(raw)
    return validate_week_start(val)


def _build_parser() -> _StrictArgumentParser:
    """トップレベルおよび move-done / filter / lint サブコマンドの引数パーサを構築する。"""
    parser = _StrictArgumentParser(
        prog="altodo.py",
        description="altodo ファイルを操作する CLI ツール（move-done / filter / lint）",
        allow_abbrev=False,
    )
    parser.add_argument(
        "--version",
        action="version",
        version=f"%(prog)s {__version__}",
    )
    subparsers = parser.add_subparsers(dest="subcommand")

    # move-done サブコマンド
    p_move = subparsers.add_parser(
        "move-done",
        help="完了 ([x])・廃止 ([~]) タスクを done ファイルへ移動する",
        allow_abbrev=False,
    )
    p_move.add_argument("file", metavar="FILE", help="移動元の .altodo ファイルパス")
    p_move.add_argument(
        "-o",
        "--done-file",
        dest="done_file",
        default=None,
        help="移動先 done ファイルパス（省略時: <stem><done-suffix><ext>）",
    )
    p_move.add_argument(
        "--done-suffix",
        dest="done_suffix",
        default=DEFAULT_DONE_SUFFIX,
        help=f"既定 done ファイル名へ付加する接尾辞（既定: {DEFAULT_DONE_SUFFIX}）",
    )
    p_move.add_argument(
        "--unit",
        choices=[u.value for u in MoveUnit],
        default=MoveUnit.SUBTREE.value,
        help="移動単位（既定: subtree）",
    )
    p_move.add_argument(
        "--after-days",
        dest="after_days",
        default=None,
        help="#done 日付が基準日から N 日以上前のタスクのみ移動する",
    )
    p_move.add_argument(
        "--include-cancelled-without-done",
        dest="include_cancelled_without_done",
        action="store_true",
        help="--after-days 指定時も #done のない廃止タスク ([~]) を移動対象に含める",
    )
    date_fmt_help = DEFAULT_DATE_FORMAT.replace("%", "%%")
    p_move.add_argument(
        "--date-format",
        dest="date_format",
        default=DEFAULT_DATE_FORMAT,
        help=f"#done の日付フォールバック書式（既定: {date_fmt_help}）",
    )
    p_move.add_argument(
        "--today",
        dest="today",
        default=None,
        help="経過日数計算の基準日 (YYYY-MM-DD)",
    )
    p_move.add_argument(
        "--allow-done-file",
        dest="allow_done_file",
        action="store_true",
        help="入力ファイルが既に done 接尾辞で終わる場合も実行を許可する",
    )
    p_move.add_argument(
        "--dedup",
        dest="dedup",
        action="store_true",
        help="done ファイルの該当セクション末尾に同一ブロックが既にある場合、重複追記をスキップする（途中失敗後の再実行用）",
    )
    p_move.add_argument(
        "--dry-run",
        dest="dry_run",
        action="store_true",
        help="ファイルへ書き込まず移動対象のみ表示する",
    )
    p_move.add_argument(
        "-v",
        "--verbose",
        dest="verbose",
        action="store_true",
        help="移動結果の要約・スキップ理由（--dry-run 併用時は対象内容）を標準出力へ表示する",
    )
    p_move.add_argument(
        "--json",
        dest="json",
        action="store_true",
        help="移動結果またはエラー情報を JSON 形式で標準出力へ出力する",
    )

    # filter サブコマンド
    p_filter = subparsers.add_parser(
        "filter",
        help="DSL または簡易オプションで絞り込んだ行を標準出力へ出力する",
        allow_abbrev=False,
    )
    p_filter.add_argument(
        "files",
        metavar="FILE",
        nargs="*",
        help="入力 .altodo ファイルパス（複数可。省略時または '-' は標準入力）",
    )
    p_filter.add_argument(
        "-p",
        "--pattern",
        dest="patterns",
        action="append",
        default=[],
        help="DSL パターン文字列（複数回指定可）",
    )
    p_filter.add_argument(
        "-s",
        "--state",
        dest="states",
        action="append",
        default=[],
        help="タスク状態（open/progress/waiting/done/cancelled、[ ]/[@] 等。カンマ区切り可）",
    )
    p_filter.add_argument(
        "--due",
        dest="dues",
        action="append",
        default=[],
        help="期日条件（due-date:CONDITION と同値）",
    )
    p_filter.add_argument(
        "--start",
        dest="starts",
        action="append",
        default=[],
        help="開始日条件（start-date:CONDITION と同値）",
    )
    p_filter.add_argument(
        "--done-date",
        dest="done_dates",
        action="append",
        default=[],
        help="完了日条件（done-date:CONDITION と同値）",
    )
    p_filter.add_argument(
        "--tag",
        dest="tags",
        action="append",
        default=[],
        help="タグ条件（tag:TAG と同値）",
    )
    p_filter.add_argument(
        "--person",
        dest="persons",
        action="append",
        default=[],
        help="担当者条件（person:NAME と同値）",
    )
    p_filter.add_argument(
        "--priority",
        dest="priority",
        action="store_true",
        help="優先度フラグ付き行（priority と同値）",
    )
    p_filter.add_argument(
        "--priority-level",
        dest="priority_levels",
        action="append",
        default=[],
        help="優先度段階条件（priority:SPEC と同値）",
    )
    p_filter.add_argument(
        "--star",
        dest="star",
        action="store_true",
        help="スターフラグ付き行（star と同値）",
    )
    p_filter.add_argument(
        "--heading",
        dest="headings",
        action="append",
        default=[],
        help="見出し配下の絞り込み（heading:REGEXP と同値）",
    )
    p_filter.add_argument(
        "--text",
        dest="texts",
        action="append",
        default=[],
        help="部分文字列一致（text:STRING と同値）",
    )
    p_filter.add_argument(
        "--regexp",
        dest="regexps",
        action="append",
        default=[],
        help="正規表現一致（regexp:REGEXP と同値）",
    )
    p_filter.add_argument(
        "--level",
        dest="levels",
        action="append",
        default=[],
        help="ネストレベル一致（level:N と同値）",
    )
    p_filter.add_argument(
        "--combine",
        choices=[m.value for m in CombineMode],
        default=CombineMode.AND.value,
        help="複数条件の結合方法（既定: and）",
    )
    p_filter.add_argument(
        "--invert",
        action="store_true",
        help="結合後の述語結果を反転する",
    )
    p_filter.add_argument(
        "-c",
        "--context",
        choices=[c.value for c in DisplayContext],
        default=DisplayContext.HEADING_ONLY.value,
        help="表示コンテキスト（既定: heading-only）",
    )
    p_filter.add_argument(
        "--multiline-comment",
        dest="multiline_comment",
        choices=[m.value for m in MultilineMode],
        default=MultilineMode.AUTO.value,
        help="複数行コメントの出力制御（既定: auto）",
    )
    p_filter.add_argument(
        "-n",
        "--line-number",
        dest="line_number",
        action="store_true",
        help="各出力行の先頭に 1 始まりの行番号を N: 形式で付与する",
    )
    p_filter.add_argument(
        "--print-tag",
        dest="print_tag",
        default=None,
        help="マッチ行から指定タグ（例: id）の値を 1 行 1 値で抽出出力する",
    )
    p_filter.add_argument(
        "-q",
        "--quiet",
        action="store_true",
        help="出力を抑制し、マッチあり=終了コード 0、0 件=終了コード 1 を返す",
    )
    p_filter.add_argument(
        "--count",
        action="store_true",
        help="マッチ件数のみを標準出力へ 1 行で出力する",
    )
    p_filter.add_argument(
        "--count-by",
        dest="count_by",
        default=None,
        metavar="SPEC",
        help="状態・担当者・タグ値別に件数を集計出力する（state | person | tag:NAME）",
    )
    p_filter.add_argument(
        "--count-include-others",
        dest="count_include_others",
        action="store_true",
        help="--count 時にタスク行以外のマッチ行も計上する",
    )
    p_filter.add_argument(
        "--case-sensitive",
        dest="case_sensitive",
        action="store_true",
        help="テキスト・正規表現・見出し照合で大文字小文字を区別する",
    )
    p_filter.add_argument(
        "--date-format",
        dest="date_format",
        default=DEFAULT_DATE_FORMAT,
        help=f"入力および条件内の日付書式（既定: {date_fmt_help}）",
    )
    p_filter.add_argument(
        "--week-start",
        dest="week_start",
        default=str(DEFAULT_WEEK_START),
        help=f"this-week 判定の週開始曜日 0〜6（既定: {DEFAULT_WEEK_START}）",
    )
    p_filter.add_argument(
        "--today",
        dest="today",
        default=None,
        help="相対日付条件の基準日 (YYYY-MM-DD)",
    )

    # lint サブコマンド
    p_lint = subparsers.add_parser(
        "lint",
        help=".altodo ファイルの構文・整合性の問題を検出する",
        allow_abbrev=False,
    )
    p_lint.add_argument(
        "files",
        metavar="FILE",
        nargs="*",
        help="検査する .altodo ファイルパス（複数可。省略時または '-' は標準入力）",
    )
    p_lint.add_argument(
        "--date-format",
        dest="date_format",
        default=DEFAULT_DATE_FORMAT,
        help=f"#done および日付検査の書式（既定: {date_fmt_help}）",
    )
    p_lint.add_argument(
        "--ref",
        dest="ref_files",
        action="append",
        default=[],
        metavar="FILE",
        help="#id / #dep 解決のみに参照する補助 .altodo ファイル（複数指定可。自身の警告は出さない）",
    )
    p_lint.add_argument(
        "--ignore",
        dest="ignore_codes",
        action="append",
        default=[],
        metavar="CODE",
        help="無視する検査コード（複数指定・カンマ区切り可）",
    )
    p_lint.add_argument(
        "--max-depth",
        dest="max_depth",
        default=None,
        metavar="N",
        help="許容する最大ネスト深さ（ルート=0。超過を max-depth-exceeded で報告）",
    )
    p_lint.add_argument(
        "--max-line-length",
        dest="max_line_length",
        default=None,
        metavar="N",
        help="許容する最大行文字数（超過を line-too-long で報告）",
    )
    p_lint.add_argument(
        "--max-roots-per-heading",
        dest="max_roots_per_heading",
        default=None,
        metavar="N",
        help="1 見出し配下の最大ルートタスク数（超過を too-many-roots-per-heading で報告）",
    )
    p_lint.add_argument(
        "--require-id",
        dest="require_id",
        metavar="{roots,all}",
        default=None,
        help="タスク行への #id 必須範囲（roots または all。欠如を missing-id で報告）",
    )
    p_lint.add_argument(
        "--id-pattern",
        dest="id_pattern",
        default=None,
        metavar="REGEX",
        help="#id 値が完全一致すべき正規表現（不一致を invalid-id-format で報告）",
    )

    return parser


def _format_skip_summary(stats: SkipStats) -> str:
    """move-done -v 用のスキップ理由要約文字列を生成する。"""
    parts: list[str] = []
    if stats.open_children:
        parts.append(f"{stats.open_children} with unfinished child")
    if stats.missing_done:
        parts.append(f"{stats.missing_done} missing #done")
    if stats.too_recent:
        parts.append(f"{stats.too_recent} too recent")
    return f"Skipped {stats.total} finished task(s): {', '.join(parts)}"


def _run_move_done(args: argparse.Namespace) -> int:
    """move-done サブコマンドを実行する。"""
    after_days = (
        _parse_non_neg_int_arg(args.after_days)
        if args.after_days is not None
        else None
    )
    today = parse_today_option(args.today)
    plan = plan_move_done(
        args.file,
        done_file=args.done_file,
        done_suffix=args.done_suffix,
        unit=MoveUnit(args.unit),
        after_days=after_days,
        date_format=args.date_format,
        today=today,
        allow_done_file=args.allow_done_file,
        include_cancelled_without_done=args.include_cancelled_without_done,
        dedup=args.dedup,
    )
    moved_count = execute_move_done(plan, dry_run=args.dry_run)

    if args.json:
        payload = {
            "status": "ok",
            "dry_run": bool(args.dry_run),
            "source_file": plan.source_path,
            "done_file": plan.done_path,
            "unit": args.unit,
            "moved": moved_count,
            "deduplicated": plan.deduplicated_count,
            "skipped": {
                "total": plan.skip_stats.total,
                "missing_done": plan.skip_stats.missing_done,
                "too_recent": plan.skip_stats.too_recent,
                "open_children": plan.skip_stats.open_children,
            },
            "files_modified": (not args.dry_run) and moved_count > 0,
        }
        sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
        return int(ExitCode.OK)

    if args.dry_run:
        dedup_note = (
            f" ({plan.deduplicated_count} already in done file, would skip duplicate append)"
            if plan.deduplicated_count > 0
            else ""
        )
        sys.stdout.write(
            f"[dry-run] Would move {moved_count} task(s) to {plan.done_path}{dedup_note}\n"
        )
        if args.verbose and plan.entries:
            for entry in plan.entries:
                if entry.heading_path:
                    path_str = " > ".join(
                        f"{'#' * lv} {txt}" for lv, txt in entry.heading_path
                    )
                    sys.stdout.write(f"--- {path_str} ---\n")
                for line in entry.lines:
                    sys.stdout.write(f"{line}\n")
        if args.verbose and plan.skip_stats.total > 0:
            sys.stdout.write(_format_skip_summary(plan.skip_stats) + "\n")
    elif args.verbose:
        if moved_count == 0:
            sys.stdout.write("Moved 0 task(s) (no files modified)\n")
        else:
            dedup_note = (
                f" ({plan.deduplicated_count} already in done file, skipped duplicate append)"
                if plan.deduplicated_count > 0
                else ""
            )
            sys.stdout.write(
                f"Moved {moved_count} task(s) to {plan.done_path}{dedup_note}\n"
            )
        if plan.skip_stats.total > 0:
            sys.stdout.write(_format_skip_summary(plan.skip_stats) + "\n")

    return int(ExitCode.OK)


def _build_filter_predicates(
    args: argparse.Namespace, config: FilterConfig
) -> list[LinePredicate]:
    """filter の CLI 引数から述語リストを構築する。"""
    predicates: list[LinePredicate] = []

    for pat in args.patterns:
        _warn_if_ambiguous_space_pattern(pat)
        predicates.append(compile_dsl(pat, config))

    for state_spec in args.states:
        state_set = parse_state_option(state_spec)
        predicates.append(
            lambda doc, idx, sts=state_set: doc.lines[idx].kind == LineKind.TASK
            and doc.lines[idx].state in sts
        )

    for cond in args.dues:
        predicates.append(compile_single_pattern("due-date", cond, config))
    for cond in args.starts:
        predicates.append(compile_single_pattern("start-date", cond, config))
    for cond in args.done_dates:
        predicates.append(compile_single_pattern("done-date", cond, config))
    for tag in args.tags:
        predicates.append(compile_single_pattern("tag", tag, config))
    for person in args.persons:
        predicates.append(compile_single_pattern("person", person, config))
    if args.priority:
        predicates.append(compile_dsl("priority", config))
    for spec in args.priority_levels:
        predicates.append(compile_single_pattern("priority", spec, config))
    if args.star:
        predicates.append(compile_dsl("star", config))
    for h_pat in args.headings:
        predicates.append(compile_single_pattern("heading", h_pat, config))
    for text in args.texts:
        predicates.append(compile_single_pattern("text", text, config))
    for rx in args.regexps:
        predicates.append(compile_single_pattern("regexp", rx, config))
    for level in args.levels:
        predicates.append(compile_single_pattern("level", level, config))

    if not predicates and args.print_tag:
        predicates.append(
            compile_single_pattern("tag", args.print_tag.lstrip("#"), config)
        )
    elif not predicates and args.count_by:
        cb_mode, cb_tag = validate_count_by(args.count_by)
        if cb_mode == "state":
            predicates.append(compile_dsl("task", config))
        elif cb_mode == "person":
            predicates.append(compile_dsl("task or comment", config))
        elif cb_tag is not None:
            predicates.append(compile_single_pattern("tag", cb_tag, config))

    return predicates


def _validate_readable_file(path: str) -> None:
    """ファイルパス（'-' 以外）の実在・通常ファイル・読み取り可否を事前検証する。"""
    if not os.path.exists(path):
        raise FileOperationError(f"{path}: ファイルが存在しません。")
    if os.path.isdir(path):
        raise FileOperationError(f"{path}: ディレクトリは指定できません。")
    if not os.access(path, os.R_OK):
        raise FileOperationError(f"{path}: 読み込み権限がありません。")


def _load_input_document(path: str, date_format: str) -> ParsedDocument:
    """ファイルパスまたは '-'（標準入力）から ParsedDocument を構築する。"""
    if path == "-":
        raw_bytes = sys.stdin.buffer.read()
        has_bom = raw_bytes.startswith(b"\xef\xbb\xbf")
        lines, newline, has_trailing = decode_altodo_bytes(raw_bytes, "<stdin>")
    else:
        lines, newline, has_trailing, has_bom = _read_altodo_file_with_bom(path)
    return parse_document(
        lines,
        newline=newline,
        has_trailing_newline=has_trailing,
        date_format=date_format,
        has_bom=has_bom,
    )


def _run_filter(args: argparse.Namespace) -> int:
    """filter サブコマンドを実行する。"""
    validate_date_format(args.date_format)
    week_start = _parse_week_start_arg(args.week_start)
    today = parse_today_option(args.today)
    config = FilterConfig(
        today=today,
        date_format=args.date_format,
        week_start=week_start,
        case_sensitive=args.case_sensitive,
    )

    if args.count_by is not None:
        validate_count_by(args.count_by)
        if args.count or args.quiet or args.print_tag is not None:
            raise CliUsageError(
                "--count-by は --count・--quiet・--print-tag と同時指定できません。"
            )

    if args.print_tag is not None:
        clean_ptag = args.print_tag.lstrip("#")
        if not clean_ptag or not _TAG_KEY_RE.match(clean_ptag):
            raise CliUsageError(
                f"--print-tag に不正なタグ名が指定されました: '{args.print_tag}'"
            )
        print_tag_lower: str | None = clean_ptag.lower()
    else:
        print_tag_lower = None

    predicates = _build_filter_predicates(args, config)
    combined = combine_predicates(
        predicates,
        mode=CombineMode(args.combine),
        invert=args.invert,
    )

    input_paths = args.files if args.files else ["-"]
    # N8: -q の早期終了でも未存在ファイル等のエラーを順序非依存で検知する
    for path in input_paths:
        if path != "-":
            _validate_readable_file(path)

    multi_file = len(input_paths) > 1
    total_count = 0
    any_matched = False
    cb_docs: list[ParsedDocument] = []
    cb_matched: list[list[int]] = []

    for path in input_paths:
        doc = _load_input_document(path, args.date_format)
        matched = match_document_lines(doc, combined)
        if matched:
            any_matched = True

        if args.quiet:
            if any_matched:
                return int(ExitCode.OK)
            continue

        if args.count_by is not None:
            cb_docs.append(doc)
            cb_matched.append(matched)
            continue

        if args.count:
            total_count += count_matches(
                doc, matched, include_others=args.count_include_others
            )
            continue

        if print_tag_lower is not None:
            for idx in matched:
                for tname, tval in doc.line_tags(idx):
                    if tname.lower() == print_tag_lower and tval is not None:
                        sys.stdout.write(f"{tval}\n")
            continue

        display_indices = compute_display_lines(
            doc,
            matched,
            context=DisplayContext(args.context),
            multiline_mode=MultilineMode(args.multiline_comment),
        )
        if not display_indices:
            continue
        if multi_file:
            prefix = f"{path}:"
            for idx in display_indices:
                if args.line_number:
                    sys.stdout.write(f"{prefix}{idx + 1}:{doc.lines[idx].raw}\n")
                else:
                    sys.stdout.write(f"{prefix}{doc.lines[idx].raw}\n")
        else:
            output = format_output_lines(
                doc, display_indices, line_numbers=args.line_number
            )
            if output:
                sys.stdout.write(output)

    if args.quiet:
        return int(ExitCode.OK if any_matched else ExitCode.RUNTIME_ERROR)
    if args.count_by is not None:
        for key, cnt in count_by_group(cb_docs, cb_matched, args.count_by):
            sys.stdout.write(f"{key}\t{cnt}\n")
        return int(ExitCode.OK)
    if args.count:
        sys.stdout.write(f"{total_count}\n")
    return int(ExitCode.OK)


def _run_lint(args: argparse.Namespace) -> int:
    """lint サブコマンドを実行する（問題 0 件=終了コード 0、1 件以上=終了コード 1）。"""
    validate_date_format(args.date_format)
    ignored = validate_lint_ignore_codes(args.ignore_codes)
    rules = LintRules(
        max_depth=(
            _parse_non_neg_int_arg(args.max_depth)
            if args.max_depth is not None
            else None
        ),
        max_line_length=(
            _parse_non_neg_int_arg(args.max_line_length)
            if args.max_line_length is not None
            else None
        ),
        max_roots_per_heading=(
            _parse_non_neg_int_arg(args.max_roots_per_heading)
            if args.max_roots_per_heading is not None
            else None
        ),
        require_id=args.require_id,
        id_pattern=args.id_pattern,
    )
    validate_lint_rules(rules)
    input_paths = args.files if args.files else ["-"]
    docs: list[tuple[str, ParsedDocument]] = []
    for path in input_paths:
        label = "<stdin>" if path == "-" else path
        docs.append((label, _load_input_document(path, args.date_format)))
    ref_docs: list[tuple[str, ParsedDocument]] = []
    for ref_path in args.ref_files:
        ref_label = "<stdin>" if ref_path == "-" else ref_path
        ref_docs.append((ref_label, _load_input_document(ref_path, args.date_format)))
    results = lint_documents(
        docs, ref_docs=ref_docs, ignore_codes=ignored, rules=rules
    )
    for label, issue in results:
        sys.stdout.write(
            f"{label}:{issue.line_no}: {issue.code}: {issue.message}\n"
        )
    return int(ExitCode.OK if not results else ExitCode.RUNTIME_ERROR)


def main(argv: Sequence[str] | None = None) -> int:
    """CLI メインエントリポイント。終了コードを返す。"""
    raw_argv = list(argv) if argv is not None else sys.argv[1:]
    parser = _build_parser()
    args: argparse.Namespace | None = None
    try:
        args = parser.parse_args(raw_argv)
        if args.subcommand is None:
            raise CliUsageError(
                "サブコマンドを指定してください（move-done、filter、または lint）。"
            )
        if args.subcommand == "move-done":
            return _run_move_done(args)
        if args.subcommand == "filter":
            return _run_filter(args)
        if args.subcommand == "lint":
            return _run_lint(args)
        raise CliUsageError(f"未知のサブコマンドです: '{args.subcommand}'")
    except AltodoError as exc:
        want_json = (
            args is not None
            and args.subcommand == "move-done"
            and bool(getattr(args, "json", False))
        ) or ("move-done" in raw_argv and "--json" in raw_argv)
        if want_json:
            err_payload: dict[str, object] = {
                "status": (
                    "partial_failure"
                    if isinstance(exc, PartialMoveError)
                    else "error"
                ),
                "exit_code": int(exc.exit_code),
                "error": exc.message,
                "hint": exc.hint,
                "done_written": isinstance(exc, PartialMoveError),
            }
            if isinstance(exc, PartialMoveError):
                err_payload["source_file"] = exc.source_path
                err_payload["done_file"] = exc.done_path
            sys.stdout.write(json.dumps(err_payload, ensure_ascii=False) + "\n")
        else:
            sys.stderr.write(f"error: {exc.message}\n")
            if exc.hint:
                sys.stderr.write(f"hint: {exc.hint}\n")
        return int(exc.exit_code)
    except BrokenPipeError:
        try:
            sys.stdout.close()
        except OSError:
            pass
        return int(ExitCode.OK)


if __name__ == "__main__":
    raise SystemExit(main())
