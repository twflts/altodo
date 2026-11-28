# altodo.py CLI Quick Reference (Compact)

`altodo.py`: single-file Python CLI for `.altodo` files. Python 3.10+, standard library only, MIT licensed.
Companion to `altodo_spec_compact.md` (format rules). Full specification: `doc/spec.md`.


## Subcommands & Quick Examples

- `filter`: read-only; prints matching lines or tag values to stdout (LF); supports multiple files or stdin
- `move-done`: destructive; moves finished tasks (`[x]`, `[~]`) to a done file. Always preview with `--dry-run -v` before mutating important files
- `lint`: read-only; detects 14 default codes (`unclosed-code-fence`, `unclosed-comment-fence`, `done-missing-timestamp`, `cancelled-missing-timestamp`, `open-with-done-tag`, `duplicate-done-tag`, `empty-id`, `duplicate-id`, `dangling-dep`, `circular-dep` [O(V+E) Tarjan SCC], `empty-seq-tasks`, `invalid-date`, `invalid-indent`, `invalid-task-syntax`) plus 5 opt-in rule codes (`--max-depth N` -> `max-depth-exceeded`, `--max-line-length N` -> `line-too-long`, `--max-roots-per-heading N` -> `too-many-roots-per-heading`, `--require-id {roots,all}` -> `missing-id`, `--id-pattern RX` -> `invalid-id-format`). Multiple `FILE` args share one `#id`/`#dep` namespace; `--ref FILE` resolves `#id`/`#dep` without linting ref; `--ignore CODE` suppresses codes (exit `0` clean, `1` issues, `2` usage)
- Global: `--version` prints version; argparse option abbreviation is disabled (`allow_abbrev=False`)

```bash
# Open & in-progress tasks only, no headings, with 1-based line numbers
python3 altodo.py filter todo.altodo -s "[ ],[@]" -c none -n

# Parenthesized expression: open/progress, priority >= 2, due this week
python3 altodo.py filter todo.altodo -p "(open or progress) and priority:>=2 and due-date:this-week"

# Extract all #id values across todo + done files
python3 altodo.py filter todo.altodo todo_done.altodo --print-tag id

# Preview then move finished tasks completed 7+ days ago
python3 altodo.py move-done todo.altodo --dry-run -v
python3 altodo.py move-done todo.altodo -o todo_done.altodo --after-days 7 -v

# Lint with done file as ID reference only (or suppress specific codes)
python3 altodo.py lint todo.altodo --ref todo_done.altodo
python3 altodo.py lint todo.altodo --ignore dangling-dep
```


## `filter` Subcommand

```text
python3 altodo.py filter [FILE...] [OPTIONS]
```

Omitting `FILE` or passing `-` reads stdin. Multiple files prefix line output with `PATH:`. Zero filter conditions fails with exit `2` (use `-p any-line` for all lines; `--print-tag TAG` auto-filters by `tag:TAG`).


### Condition Options (repeatable; combined with `--combine`, default `and`)

- `-p, --pattern DSL`: DSL expression or legacy pattern
- `-s, --state STATES`: comma-separated OR list (`open,progress,waiting,done,cancelled` | `[ ],[@],[w],[x],[~]` | single char)
- `--due / --start / --done-date COND`: same as `due-date:COND`, `start-date:COND`, `done-date:COND`
- `--tag TAG` / `--person NAME`: leading `#` / `@` optional
- `--priority` / `--priority-level SPEC` / `--star`: priority flag, level (`1`-`3`, `>=2`), star flag
- `--heading RX` / `--text STR` / `--regexp RX` / `--level N`: Python `re` regex, substring, nest level (`indent // 4`)
- `--combine {and,or}` (default `and`) / `--invert` (default off)


### Output & Date Options

- `-c, --context {heading-only,parents,all,none}` (default `heading-only`): parent headings / headings+ancestor tasks / headings+multiline comments / matches only
- `--multiline-comment {auto,show,hide}` (default `auto`): `auto` shows multiline comments only with `--context all`
- `-n, --line-number`: prefix every output line with 1-based source line number `N:`
- `--print-tag TAG`: print values of `TAG` (one per line) from matched lines
- `-q, --quiet`: suppress output; exit `0` if any match, `1` if 0 matches (all input file paths are pre-checked for existence/readability)
- `--count` / `--count-include-others`: print count only (default counts task lines only)
- `--count-by {state,person,tag:NAME}`: print grouped counts as `KEY<TAB>COUNT` (auto-adds default filter if no condition given; mutually exclusive with `--count`/`-q`/`--print-tag`)
- `--case-sensitive`: case-sensitive matching for text/regexp/heading patterns (default insensitive)
- `--date-format FMT` (default `%Y-%m-%d`) / `--week-start 0..6` (default `0`=Sun) / `--today YYYY-MM-DD`


## DSL Grammar & Reference

Operator and pattern names are strictly lowercase. Regex engine: Python `re`.

```text
Simple (14):
  open | progress | waiting | done | cancelled | priority | star
  has-multiline-comment | task | comment | multiline-comment | heading | empty-line | any-line

With arg (19):
  tag:NAME | tag:NAME:VAL | person:NAME | priority:SPEC (1-3 | OP+1-3, OP in >,<,=,>=,<=)
  text:STR | regexp:RX | level:N | heading:RX | tag-value:KEY (VAL | (V1 V2) | (OP NUM))
  state-any:S1,S2 (names only: open|progress|waiting|done|cancelled; not [ ]) | has-any-flag:star,priority | has-any-tag:T1,T2 | has-all-tags:T1,T2 | has-any-person:P1,P2
  parent-task-regexp:RX | root-task-regexp:RX | multiline-comment-contains:RX
  due-date:COND | start-date:COND | done-date:COND

Date COND (DATE uses --date-format):
  Common  : today | tomorrow | this-week | this-month
            within:N (0..+N days) | recent:N (-N..0 days) | past:N (>= N days ago)
            DATE | before:DATE | after:DATE | between:START:END
  Specific: due-date -> overdue | start-date -> passed, not-yet | done-date -> passed

Logic:
  Expression (preferred): not > and > or, (), quoted arg kind:"..." works both standalone and in expressions (only \" and \\ escapes valid; write regexp:"^\\[ \\]" or unquoted regexp:^\[ \]; match #owner:"john doe" via tag:"owner:john doe" or tag-value:"owner john doe"), max depth 64
  Legacy (compatible)   : and:P1,P2 | or:P1,P2 | not:P (use "|" inside multi-value args)
```


## `move-done` Subcommand

```text
python3 altodo.py move-done FILE [OPTIONS]
```

`FILE` must be a regular readable/writable file (stdin `-` is rejected with exit `2`).

- `-o, --done-file PATH`: target file (default `<stem>_done<ext>`, e.g. `todo.altodo` -> `todo_done.altodo`)
- `--done-suffix STR`: suffix when `-o` omitted (default `_done`; empty, `/`, `\`, `..`, NUL rejected)
- `--unit {subtree,line}` (default `subtree`): `subtree` = root finished task whose entire subtree is finished; `line` = single finished task + its multiline comment
- `--after-days N`: require valid `#done` on every moved task, resolved local date >= N days before today
- `--include-cancelled-without-done`: allow moving `[~]` without `#done` even when `--after-days` is set
- `--date-format FMT` (default `%Y-%m-%d`) / `--today YYYY-MM-DD`: `#done` fallback format / reference date
- `--allow-done-file`: allow running on a file whose stem already ends with `--done-suffix`
- `--dedup`: skip appending entries that already match the target section tail of the done file (for recovery retries after a partial failure; off by default so identical-text same-day tasks are never dropped)
- `--dry-run` / `-v, --verbose` / `--json`: preview without writing / verbose summary + skip reasons / machine-readable JSON object on stdout (both success and error)


### `move-done` Semantics

- Silent on normal success without `--dry-run`, `-v`, or `--json`. No files created or modified when 0 tasks qualify
- Preserves full parent heading path (ATX & Setext normalized to ATX; `#` inside code fences and YAML front matter ignored; follows blank-line-after-heading style of existing done file; duplicate headings in done file target the first occurrence). Headless tasks go to top (before first heading)
- Unclosed comment code fences are treated as plain comment text (never swallow following headings or open tasks)
- `#done` resolution: offset ISO 8601 (`Z`/`±HH:MM`/`±HHMM`/`±HH`, arbitrary fractional seconds) and 9+ digit Unix timestamps convert to local calendar date; naive ISO 8601 uses written date
- Atomic write order: `done file -> source file` with pre-write concurrent-edit check (mtime/size/inode). Preserves symlink target (hard links are unlinked on `os.replace`), mode (new done uses `0o666 & ~umask`), LF/CRLF (new done inherits source), trailing newline, and UTF-8 BOM. On a partial failure where the done file succeeded but the source write failed (exit `3`, `--json` `"status": "partial_failure"`), rerun with `--dedup` to remove the already-appended entries from the source without duplicating them


## Exit Codes & Agent Pitfalls

- `0`: success (including 0 filter matches, 0 tasks moved, and `--dry-run`)
- `1`: runtime/precondition error (missing file, permissions, invalid UTF-8 or NUL byte, same source/done file, `_done` guard)
- `2`: usage/syntax error (no filter condition, `move-done -`, bad DSL/regex/date, `not:a,b`, `between` with `START > END`)
- `3`: partial move failure (`move-done` updated done file but failed to update source file; recover with `--dedup`)
- Filter ignores inline elements (`#tag`, `@person`, dates) inside inline code spans, fenced code blocks, and Markdown headings
- Task lines strictly require space indentation, lowercase 5 states, and a trailing space or EOL (tabs, `[X]`, `[x](url)` are not tasks)
- Quote arguments containing spaces/operators inside expressions (e.g. `text:"a, b" and open`); unquoted `text:foo or tag:x` emits a warning to stderr
- Pin `--today YYYY-MM-DD` in automated runs or tests for deterministic relative-date results
