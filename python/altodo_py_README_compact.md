# altodo.py CLI Quick Reference (Compact)

`altodo.py`: single-file Python CLI for `.altodo` files. Python 3.10+, standard library only, MIT licensed.
Companion to `altodo_spec_compact.md` (format rules). Full specification: `doc/spec.md`.


## Subcommands & Quick Examples

- `filter`: read-only; prints matching lines to stdout (LF)
- `move-done`: destructive; moves finished tasks (`[x]`, `[~]`) to a done file. Always preview with `--dry-run -v` before mutating important files

```bash
# Open & in-progress tasks only, no headings, with 1-based line numbers
python3 altodo.py filter todo.altodo -s "[ ],[@]" -c none -n

# Parenthesized expression: open/progress, priority >= 2, due this week
python3 altodo.py filter todo.altodo -p "(open or progress) and priority:>=2 and due-date:this-week"

# Read from stdin and print task count only
cat todo.altodo | python3 altodo.py filter - --tag work --count

# Preview then move finished tasks completed 7+ days ago
python3 altodo.py move-done todo.altodo --dry-run -v
python3 altodo.py move-done todo.altodo -o todo_done.altodo --after-days 7 -v
```


## `filter` Subcommand

```text
python3 altodo.py filter [FILE] [OPTIONS]
```

Omitting `FILE` or passing `-` reads stdin. Passing zero filter conditions fails with exit code `2` (use `-p any-line` for all lines).


### Condition Options (repeatable; combined with `--combine`, default `and`)

- `-p, --pattern DSL`: DSL expression or legacy pattern
- `-s, --state STATES`: comma-separated OR list (`open,progress,waiting,done,cancelled` | `[ ],[@],[w],[x],[~]` | single char)
- `--due / --start / --done-date COND`: same as `due-date:COND`, `start-date:COND`, `done-date:COND`
- `--tag TAG` / `--person NAME`: leading `#` / `@` optional
- `--priority` / `--priority-level SPEC` / `--star`: priority flag, level (`1`-`3`, `>=2`), star flag
- `--heading RX` / `--text STR` / `--regexp RX` / `--level N`: Python `re` regex, substring, nest level (`indent // 4`)
- `--combine {and,or}` (default `and`) / `--invert` (default off)


### Output & Date Options

- `-c, --context {heading-only,all,none}` (default `heading-only`): include parent headings / headings+multiline comments / matches only
- `--multiline-comment {auto,show,hide}` (default `auto`): `auto` shows multiline comments only with `--context all`
- `-n, --line-number`: prefix every output line with 1-based source line number `N:`
- `--count` / `--count-include-others`: print count only (default counts task lines only)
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
  state-any:S1,S2 | has-any-flag:star,priority | has-any-tag:T1,T2 | has-all-tags:T1,T2 | has-any-person:P1,P2
  parent-task-regexp:RX | root-task-regexp:RX | multiline-comment-contains:RX
  due-date:COND | start-date:COND | done-date:COND

Date COND (DATE uses --date-format):
  Common  : today | tomorrow | this-week | this-month | within:N | past:N
            DATE | before:DATE | after:DATE | between:START:END
  Specific: due-date -> overdue | start-date -> passed, not-yet | done-date -> passed

Logic:
  Expression (preferred): not > and > or, (), quoted arg text:"a, b" (escapes: \" \\), max depth 64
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
- `--date-format FMT` (default `%Y-%m-%d`) / `--today YYYY-MM-DD`: `#done` fallback format / reference date
- `--allow-done-file`: allow running on a file whose stem already ends with `--done-suffix`
- `--dry-run` / `-v, --verbose`: no writes + preview / print `Moved N task(s) to PATH` on success


### `move-done` Semantics

- Silent on normal success (pass `-v` for summary). No files created or modified when 0 tasks qualify
- Preserves full parent heading path (ATX & Setext normalized to ATX; `#` inside code fences ignored) via longest-prefix match (first match on duplicates)
- `#done` resolution: offset ISO 8601 (`Z`/`±HH:MM`/`±HHMM`) and 9+ digit Unix timestamps convert to local calendar date; naive ISO 8601 uses written date
- Atomic write order: `done file -> source file` (preserves symlink target, mode, and LF/CRLF; on source failure, done file stays intact to prevent task loss)


## Exit Codes & Agent Pitfalls

- `0`: success (including 0 filter matches, 0 tasks moved, and `--dry-run`)
- `1`: runtime/precondition error (missing file, permissions, invalid UTF-8 or NUL byte, same source/done file, `_done` guard)
- `2`: usage/syntax error (no filter condition, `move-done -`, bad DSL/regex/date, `not:a,b`, `between` with `START > END`)
- Filter ignores inline elements (`#tag`, `@person`, dates) inside inline code spans, fenced code blocks, and Markdown headings
- Task lines strictly require space indentation, lowercase 5 states, and a trailing space or EOL (tabs, `[X]`, `[x](url)` are not tasks)
- Pin `--today YYYY-MM-DD` in automated runs or tests for deterministic relative-date results
