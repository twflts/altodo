;;; altodo.el --- Major mode for editing altodo files -*- lexical-binding: t; -*-

;; Copyright (C) 2026 altodo contributors

;; Author: twofaults
;; Maintainer: twofaults
;; Created: January 27, 2026
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (markdown-mode "2.6"))
;; Keywords: outlines, convenience, text
;; URL: https://github.com/twflts/altodo

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; altodo-mode is a major mode for editing altodo files, which are
;; Markdown-based TODO files with enhanced task management features.
;;
;; Features:
;; - Syntax highlighting for task states, flags, tags, and dates
;; - Task state management with keyboard shortcuts
;; - Nested task support with proper indentation
;; - Integration with markdown-mode for Markdown compatibility
;; - Sidebar with filters and match counts.  A filter is a DSL pattern
;;   (for example "and:open,priority") or, in a trusted settings file, a
;;   lambda.  Several filters can be combined with AND or OR
;; - Mini calendar and per-day agenda in the sidebar, and a list of the
;;   headings of the buffer that jumps to a heading
;; - Per-directory settings in `.altodo-locals.el'.  Code in this file is
;;   not run unless `altodo-locals-code-policy' allows it
;; - Moving done tasks to a "_done" file, by hand or with a timer
;; - Commands for investigating a problem are in the separate file
;;   `altodo-debug.el'
;;
;; Usage:
;; Add the following to your init file:
;;   (require 'altodo)
;;   (add-to-list 'auto-mode-alist '("\\.altodo\\'" . altodo-mode))

;;; Code:

(require 'markdown-mode)
(require 'cl-lib)
(require 'calendar)
(require 'parse-time)
(require 'altodo-calendar)

;; Variables defined later in this file.  A `let' of a variable that is not
;; yet declared special would bind it lexically.
(defvar altodo-show-auto-move-in-mode-line)
(defvar altodo-sidebar--combine-mode)
(defvar altodo-sidebar--buffer-alist)
(defvar altodo--count-cache)
(defvar altodo--person-in-body-regex)
(defvar read-eval)
(declare-function markdown--project-root "markdown-mode" ())

;;; Constants and Variables

;; Task state constants
(defconst altodo-state-done "x"
  "Character for completed tasks.")

(defconst altodo-state-progress "@"
  "Character for tasks in progress.")

(defconst altodo-state-waiting "w"
  "Character for waiting tasks.")

(defconst altodo-state-cancelled "~"
  "Character for cancelled tasks.")

(defconst altodo-state-open " "
  "Character for open tasks (space).")

;; Flag constants
(defconst altodo-flag-star "+"
  "Character for star flag.")

(defconst altodo-flag-priority "!"
  "Character for priority flag.")

;; Comment marker
(defconst altodo-comment-marker "///"
  "Marker for single-line comments.")

;; Special tag names
(defconst altodo-special-tag-names
  '("id" "group-start" "group-due" "done" "seq-tasks")
  "List of special tag names that get special highlighting.
Note: \\='dep\\=' is handled separately by altodo--dep-tag-matcher.")

;; Dynamic task regex based on defined state constants
(defconst altodo-task-state-chars
  (concat altodo-state-done altodo-state-progress altodo-state-waiting altodo-state-cancelled)
  "All valid task state characters.")

(defconst altodo-task-regex
  (format "^\\([ ]*\\)\\[\\([%s ]\\)\\]\\( .*\\|\\)$"
          (regexp-quote altodo-task-state-chars))
  "Regular expression for matching task lines.
Generated from the state constants.")

(defconst altodo-comment-regex
  (format "^\\([ ]*\\)%s \\(.*\\)$" (regexp-quote altodo-comment-marker))
  "Regular expression for matching comment lines.
Generated from the comment marker.")

;; Dynamic special tag regex
(defconst altodo-special-tag-regex
  (format "\\(?:^\\|[ ]\\)\\(#\\(?:%s\\)\\)\\(?::\\([^[:space:]]+\\)\\)?"
          (mapconcat 'identity altodo-special-tag-names "\\|"))
  "Regular expression for matching special tags.
Generated from the special tag names.")

;; DSL pattern constants
(defconst altodo--dsl-simple-patterns
  '("done" "progress" "waiting" "open" "cancelled" "priority" "star"
    "has-multiline-comment" "task" "comment" "multiline-comment" "heading"
    "empty-line" "any-line")
  "List of valid simple DSL patterns.")

(defconst altodo--dsl-logic-operators-regex
  "\\(and\\|or\\|not\\):"
  "Regular expression for matching DSL logic operators.")

(defconst altodo--dsl-arg-types
  '("tag" "person" "priority" "text" "regexp" "level" "heading"
    "multiline-comment-contains" "due-date" "start-date" "done-date"
    "tag-value" "parent-task-regexp" "root-task-regexp"
    "state-any" "has-any-flag" "has-any-tag" "has-any-person" "has-all-tags")
  "List of valid DSL argument types.")

(defgroup altodo nil
  "Major mode for editing altodo files."
  :prefix "altodo-"
  :group 'text)

;;; Customizable Variables

(defcustom altodo-indent-size 4
  "Number of spaces for indentation."
  :type 'integer
  :group 'altodo)

(defcustom altodo-inline-code-cache t
  "When non-nil, keep the inline code spans while fontifying.
The italic and bold matchers of `markdown-mode' search the code spans again
from the start of the text block for each candidate.  A file of tasks has few
blank lines, so a block has hundreds of lines and the fontification of a
file gets very slow.  With non-nil, the spans of a block are searched once,
and the faces are the same as with nil.  Set it to nil if the faces differ
with your version of `markdown-mode'."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-enable-markdown-in-multiline-comments t
  "When non-nil, enable Markdown formatting in multiline comments.
This includes inline elements (italic, bold, code), lists, and code blocks.
When nil, multiline comments are displayed in a single face without Markdown
formatting.

After changing this option, you may need to run \\[font-lock-fontify-buffer]
to see the changes take effect."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-auto-save nil
  "Automatically save file when task state changes."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-skk-wrap-newline t
  "Wrap newline command for SKK compatibility.
When non-nil, check SKK state before executing newline commands.
This prevents unwanted task insertion when using SKK input method."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-sidebar-modeline-enabled t
  "Whether to display filter state in sidebar modeline.
When non-nil, shows current AND/OR mode and selection mode (Single/Multiple)."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-sidebar-dynamic-count-enabled t
  "Whether to dynamically update count when multiple filters are selected.
When t, count is recalculated based on selected filters.
When nil, count shows total matches in buffer."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-done-tag-datetime-format nil
  "Date format for #done tag timestamp.
If nil, uses ISO 8601 format with timezone (YYYY-MM-DDTHH:MM:SS+HH:MM).
If non-nil, uses the same format as `altodo-date-format'.

Examples:
  nil         - 2026-02-10T14:34:00+09:00
  \"%Y/%m/%d\"  - 2026/02/10
  \"%d-%m-%Y\"  - 10-02-2026"
  :type '(choice (const :tag "ISO 8601 with timezone (YYYY-MM-DDTHH:MM:SS+HH:MM)" nil)
                 (string :tag "Custom format (same as altodo-date-format)"))
  :group 'altodo)

(defcustom altodo-use-local-timezone t
  "Whether to use local timezone for #done tag timestamp.
If t, use local timezone (from `current-time-zone').
If nil, use UTC."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-insert-id-format 'tiny-random
  "Format for generated IDs when inserting #id: tag.
The value is one of the following symbols:
  \\='uuid         - Full UUIDv7 (36 chars)
  \\='base62       - Base62 encoded UUID (21 chars): CRl6Njdf8iwWyyc32HW2H
  \\='short        - Short ID, sortable (15 chars): eBnPYIBatZhU1lG
  \\='short-random - Short ID, random first (up to 16 chars): atZhU1lGeBnPYIB
  \\='tiny         - Tiny ID, sortable (10 chars): 2C47gz6WJT
  \\='tiny-random  - Tiny ID, random first (up to 10 chars): 6WJT2C47gz"
  :type '(choice (const :tag "Full UUIDv7 (36 chars)" uuid)
                 (const :tag "Base62 encoded (21 chars)" base62)
                 (const :tag "Short ID, sortable (15 chars)" short)
                 (const :tag "Short ID, random first (15 chars)" short-random)
                 (const :tag "Tiny ID, sortable (10 chars)" tiny)
                 (const :tag "Tiny ID, random first (10 chars)" tiny-random))
  :group 'altodo)

;;; Modeline Variables

(defvar-local altodo-sidebar-modeline-string ""
  "Current filter state for the mode line of a sidebar buffer.")

;;; Regular Expressions

(defconst altodo-tag-with-value-regex
  "\\(?:^\\|[ \t]\\)\\(#[a-zA-Z0-9_-]+\\):\\(\"[^\"]*\"\\|[^[:space:]]+\\)"
  "Regular expression for matching tags with values.
Matches #tag:value or #tag:\"value with spaces\".
Matches # only when preceded by whitespace or at beginning of line.")

(defconst altodo-tag-without-value-regex
  "\\(?:^\\|[ \t]\\)\\(#[a-zA-Z0-9_-]+\\)"
  "Regular expression for matching tags without values.
Matches # only when preceded by whitespace or at beginning of line.
Callers verify that the match ends at whitespace or end of line.")

(defun altodo--tag-end-ok-p (pos)
  "Return non-nil if POS in the current buffer is whitespace or end of line."
  (let ((ch (char-after pos)))
    (or (null ch) (memq ch '(?\s ?\t ?\n)))))

(defun altodo--string-tag-end-ok-p (str pos)
  "Return non-nil if POS in STR is at end of string or whitespace."
  (or (>= pos (length str))
      (memq (aref str pos) '(?\s ?\t))))

(defun altodo--mask-inline-code (str)
  "Return STR with CommonMark inline code spans replaced by underscores.
Length and character positions are preserved so tag, person, and date
matching never hits inside backtick spans.  Backticks immediately
preceded by an odd number of backslashes do not open a code span.
Returns STR unchanged if it contains no backtick."
  (if (not (string-search "`" str))
      str
    (let ((len (length str))
          (out (copy-sequence str))
          (runs nil)
          (by-len (make-hash-table :test 'eql))
          (i 0)
          (run-count 0))
      ;; Pass 1: collect backtick runs and index positions by length.
      (while (< i len)
        (if (/= (aref str i) ?`)
            (setq i (1+ i))
          (let ((bs 0)
                (k (1- i))
                (start i))
            (while (and (>= k 0) (= (aref str k) ?\\))
              (setq bs (1+ bs) k (1- k)))
            (while (and (< i len) (= (aref str i) ?`))
              (setq i (1+ i)))
            (let ((tlen (- i start)))
              (if (= (logand bs 1) 1)
                  (progn
                    (push (vector start (1+ start) 1 nil) runs)
                    (push run-count (gethash 1 by-len))
                    (setq run-count (1+ run-count))
                    (when (> tlen 1)
                      (push (vector (1+ start) i (1- tlen) t) runs)
                      (push run-count (gethash (1- tlen) by-len))
                      (setq run-count (1+ run-count))))
                (push (vector start i tlen t) runs)
                (push run-count (gethash tlen by-len))
                (setq run-count (1+ run-count)))))))
      ;; Pass 2: monotonic O(L) matching per run length.
      (let ((runs-vec (vconcat (nreverse runs)))
            (ptrs (make-hash-table :test 'eql))
            (r 0))
        (maphash (lambda (key val) (puthash key (nreverse val) ptrs)) by-len)
        (while (< r run-count)
          (let* ((entry (aref runs-vec r))
                 (start (aref entry 0))
                 (tlen (aref entry 2))
                 (can-open (aref entry 3)))
            (if (not can-open)
                (setq r (1+ r))
              (let ((pos-list (gethash tlen ptrs)))
                (while (and pos-list (<= (car pos-list) r))
                  (setq pos-list (cdr pos-list)))
                (puthash tlen pos-list ptrs)
                (if pos-list
                    (let* ((close-idx (car pos-list))
                           (close-end (aref (aref runs-vec close-idx) 1)))
                      (dotimes (m (- close-end start))
                        (aset out (+ start m) ?_))
                      (setq r (1+ close-idx)))
                  (setq r (1+ r))))))))
      out)))

(defcustom altodo-date-format nil
  "Date format string for parsing dates.
If nil, uses YYYY-MM-DD format (ISO 8601).
If non-nil, should be a `format-time-string' compatible format.

Supported format specifiers:
  %Y - 4-digit year
  %m - 2-digit month (01-12)
  %d - 2-digit day (01-31)

Examples:
  nil         - YYYY-MM-DD (2026-02-10)
  \"%Y/%m/%d\"  - YYYY/MM/DD (2026/02/10)
  \"%d-%m-%Y\"  - DD-MM-YYYY (10-02-2026)
  \"%m/%d/%Y\"  - MM/DD/YYYY (02/10/2026)"
  :type '(choice (const :tag "YYYY-MM-DD" nil)
                 (string :tag "Custom format"))
  :group 'altodo)

(defcustom altodo-week-start-day 0
  "Day of week that starts the week (0=Sunday, 1=Monday, ..., 6=Saturday).
Used for \\='this-week\\=' filter condition in due-date and start-date filters."
  :type '(choice (const :tag "Sunday" 0)
                 (const :tag "Monday" 1)
                 (const :tag "Tuesday" 2)
                 (const :tag "Wednesday" 3)
                 (const :tag "Thursday" 4)
                 (const :tag "Friday" 5)
                 (const :tag "Saturday" 6))
  :group 'altodo)

;;; Font Lock Keywords

(defface altodo-task-open-face
  '((t :inherit font-lock-function-name-face))
  "Face for open tasks."
  :group 'altodo)

(defface altodo-task-done-face
  '((t :inherit shadow))
  "Face for completed tasks."
  :group 'altodo)

(defface altodo--task-progress-face
  '((t :inherit warning))
  "Face for tasks in progress."
  :group 'altodo)

(defface altodo-task-waiting-face
  '((t :inherit font-lock-builtin-face))
  "Face for waiting tasks."
  :group 'altodo)

(defface altodo-task-cancelled-face
  '((t :inherit shadow))
  "Face for cancelled tasks."
  :group 'altodo)

(defface altodo-task-bracket-face
  '((t :inherit font-lock-keyword-face))
  "Face for task brackets [ ]."
  :group 'altodo)

(defface altodo-task-open-text-face
  '((t :inherit default))
  "Face for open task text."
  :group 'altodo)

;; Sidebar faces
(defface altodo-sidebar-group-header-face
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face for sidebar group headers."
  :group 'altodo)

(defface altodo-sidebar-search-simple-face
  '((t :inherit font-lock-function-name-face))
  "Face for sidebar search-simple entries."
  :group 'altodo)

(defface altodo-sidebar-search-lambda-face
  '((t :inherit font-lock-variable-name-face))
  "Face for sidebar search-lambda entries."
  :group 'altodo)

(defface altodo-sidebar-command-face
  '((t :inherit font-lock-builtin-face))
  "Face for sidebar command entries."
  :group 'altodo)

(defface altodo-sidebar-separator-face
  '((t :inherit shadow))
  "Face for sidebar separators."
  :group 'altodo)

(defface altodo-sidebar-comment-face
  '((t :inherit font-lock-comment-face))
  "Face for sidebar comment entries."
  :group 'altodo)

(defface altodo-sidebar-active-filter-face
  '((t :inherit highlight :weight bold))
  "Face for active filter in sidebar."
  :group 'altodo)

(defface altodo-sidebar-selected-filter-face
  '((t :background "#4a90e2" :foreground "white"))
  "Face for selected filter in multiple selection mode."
  :group 'altodo)

(defface altodo-task-done-text-face
  '((t :inherit shadow :strike-through t))
  "Face for completed task text."
  :group 'altodo)

(defface altodo--task-progress-text-face
  '((t :inherit font-lock-variable-name-face))
  "Face for progress task text."
  :group 'altodo)

(defface altodo-task-waiting-text-face
  '((t :inherit shadow))
  "Face for waiting task text."
  :group 'altodo)

(defface altodo-task-cancelled-text-face
  '((t :inherit shadow :strike-through t))
  "Face for cancelled task text."
  :group 'altodo)

(defface altodo-comment-face
  '((t :inherit font-lock-comment-face))
  "Face for comment lines."
  :group 'altodo)

(defface altodo-flag-star-face
  '((t :inherit warning :weight bold))
  "Face for star flag."
  :group 'altodo)

;; Faces for each priority level
(defface altodo-flag-priority1-face
  '((t :inherit warning))
  "Face for single priority flag (!)."
  :group 'altodo)

(defface altodo-flag-priority1-text-face
  '((t :inherit default))
  "Face for text with single priority flag (!)."
  :group 'altodo)

(defface altodo-flag-priority2-face
  '((t :inherit warning :weight bold))
  "Face for double priority flag (!!)."
  :group 'altodo)

(defface altodo-flag-priority2-text-face
  '((t :inherit warning))
  "Face for text with double priority flag (!!)."
  :group 'altodo)

(defface altodo-flag-priority3-face
  '((t :inherit error :weight bold))
  "Face for triple priority flag (!!!)."
  :group 'altodo)

(defface altodo-flag-priority3-text-face
  '((t :inherit error :weight bold))
  "Face for text with triple priority flag (!!!)."
  :group 'altodo)

(defface altodo-flag-star-text-face
  '((t :inherit warning :weight bold))
  "Face for text in starred tasks."
  :group 'altodo)

(define-obsolete-face-alias 'altodo-flag-priority-face
  'altodo-flag-priority1-face "0.1.0")

(define-obsolete-face-alias 'altodo-flag-priority-text-face
  'altodo-flag-priority1-text-face "0.1.0")

(defface altodo-tag-face
  '((t :inherit font-lock-keyword-face))
  "Face for tags."
  :group 'altodo)

(defface altodo-tag-value-face
  '((t :inherit font-lock-constant-face))
  "Face for tag values in #name:value format."
  :group 'altodo)

(defface altodo-person-tag-face
  '((t :inherit font-lock-variable-name-face :weight bold))
  "Face for person/place tags like @smith, @john."
  :group 'altodo)

(defface altodo-dep-blocked-text-face
  '((t :inherit shadow))
  "Face for task text when dependency is not completed (blocked)."
  :group 'altodo)

(defface altodo-dep-blocked-tag-face
  '((t :inherit shadow))
  "Face for #dep: value when dependency is not completed (blocked)."
  :group 'altodo)

(defface altodo-dep-ready-tag-face
  '((t :inherit success))
  "Face for #dep: value when all dependencies are completed (ready)."
  :group 'altodo)

(defface altodo-dep-error-tag-face
  '((t :inherit error :weight bold))
  "Face for #dep: value when circular dependency is detected."
  :group 'altodo)

(defface altodo-special-tag-face
  '((t :inherit font-lock-keyword-face))
  "Face for special tags like #id, #dep, #done."
  :group 'altodo)

(defface altodo-multiline-comment-face
  '((t :inherit font-lock-comment-face))
  "Face for multiline comment lines."
  :group 'altodo)

(defface altodo-multiline-comment-list-marker-face
  '((t :inherit font-lock-type-face :weight bold))
  "Face for list markers in multiline comments."
  :group 'altodo)

(defface altodo-multiline-comment-list-text-face
  '((t :inherit font-lock-comment-face))
  "Face for list text in multiline comments."
  :group 'altodo)

(defface altodo-date-face
  '((t :inherit font-lock-string-face))
  "Face for dates (default)."
  :group 'altodo)

(defface altodo-date-start-active-face
  '((t :inherit warning))
  "Face for active start dates (today or later)."
  :group 'altodo)

(defface altodo-start-not-yet-text-face
  '((t :inherit shadow))
  "Face for task text with start date in the future (not yet started)."
  :group 'altodo)

(defface altodo-date-arrow-face
  '((t :inherit font-lock-builtin-face))
  "Face for date arrow (->)."
  :group 'altodo)

(defface altodo-date-due-overdue-face
  '((t :inherit error :weight bold))
  "Face for overdue due dates."
  :group 'altodo)

(defface altodo-date-due-today-face
  '((t :inherit warning :weight bold))
  "Face for due dates today."
  :group 'altodo)

(defface altodo-date-due-soon-face
  '((t :inherit warning :weight bold))
  "Face for due dates within 3 days (but not today)."
  :group 'altodo)

(defface altodo-due-overdue-severe-text-face
  '((t :inherit error :weight bold))
  "Face for task text with severely overdue due date (3+ days)."
  :group 'altodo)

;; UUID generation
(defconst altodo--base62-chars "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
  "Base62 character set.")

(defun altodo--integer-to-base62 (number)
  "Convert the non-negative integer NUMBER to a Base62 string.
Return \"0\" for 0."
  (let ((result ""))
    (while (> number 0)
      (setq result (concat (substring altodo--base62-chars
                                      (% number 62) (1+ (% number 62)))
                           result))
      (setq number (/ number 62)))
    (if (string= result "") "0" result)))

(defun altodo--uuid-to-base62 (uuid)
  "Convert UUID string to Base62 encoded string.
UUID can be in format with or without hyphens."
  (altodo--integer-to-base62
   (string-to-number (replace-regexp-in-string "-" "" uuid) 16)))


(defun altodo--generate-uuidv7 ()
  "Generate a UUIDv7 string as defined by RFC 9562.
The 128 bits are:
  - 48 bits: Unix timestamp in milliseconds
  - 4 bits: version (0111 = 7)
  - 12 bits: random data (rand_a)
  - 2 bits: variant (10)
  - 62 bits: random data (rand_b)

Returns a string in the format: xxxxxxxx-xxxx-7xxx-xxxx-xxxxxxxxxxxx"
  (let* ((unix-ms (floor (* 1000 (float-time))))
         (version-and-rand-a (logior (ash 7 12) (random (ash 1 12))))
         (variant-and-rand-b (logior (ash 2 62) (random (ash 1 62)))))
    (format "%08x-%04x-%04x-%04x-%012x"
            (ash unix-ms -16)
            (logand unix-ms #xFFFF)
            version-and-rand-a
            (ash variant-and-rand-b -48)
            (logand variant-and-rand-b #xFFFFFFFFFFFF))))

(defun altodo--generate-short-id-sortable ()
  "Generate a sortable short ID (15 characters).
Format: timestamp (42 bits) + random (48 bits) in Base62.
Timestamp comes first for chronological sorting."
  (let* ((time (current-time))
         (unix-ms (+ (* (truncate (time-to-seconds time)) 1000)
                     (/ (nth 2 time) 1000)))
         (ts-42 (logand unix-ms #x3FFFFFFFFFF))
         (rand-48 (+ (random (expt 2 16))
                     (ash (random (expt 2 16)) 16)
                     (ash (random (expt 2 16)) 32)))
         (combined (+ (ash ts-42 48) rand-48)))
    (altodo--integer-to-base62 combined)))

(defun altodo--generate-short-id-random ()
  "Generate a short ID with random first (15 characters).
Format: random (48 bits) + timestamp (42 bits) in Base62.
Random part comes first for better visual distinction."
  (let* ((time (current-time))
         (unix-ms (+ (* (truncate (time-to-seconds time)) 1000)
                     (/ (nth 2 time) 1000)))
         (ts-42 (logand unix-ms #x3FFFFFFFFFF))
         (rand-48 (+ (random (expt 2 16))
                     (ash (random (expt 2 16)) 16)
                     (ash (random (expt 2 16)) 32)))
         (combined (+ (ash rand-48 42) ts-42)))
    (altodo--integer-to-base62 combined)))

(defun altodo--generate-tiny-id-sortable ()
  "Generate a sortable tiny ID (10 characters).
Format: timestamp (32 bits) + random (24 bits) in Base62.
Timestamp comes first for chronological sorting."
  (let* ((unix-sec (truncate (time-to-seconds (current-time))))
         (ts-32 (logand unix-sec #xFFFFFFFF))
         (rand-24 (random (expt 2 24)))
         (combined (+ (ash ts-32 24) rand-24)))
    (altodo--integer-to-base62 combined)))

(defun altodo--generate-tiny-id-random ()
  "Generate a tiny ID with random first (10 characters).
Format: random (24 bits) + timestamp (32 bits) in Base62.
Random part comes first for better visual distinction."
  (let* ((unix-sec (truncate (time-to-seconds (current-time))))
         (ts-32 (logand unix-sec #xFFFFFFFF))
         (rand-24 (random (expt 2 24)))
         (combined (+ (ash rand-24 32) ts-32)))
    (altodo--integer-to-base62 combined)))

(defun altodo--generate-id ()
  "Generate an ID based on `altodo-insert-id-format' setting.
Returns a string in the format specified by `altodo-insert-id-format':
  - uuid: Full UUIDv7 (36 chars)
  - base62: Base62 encoded UUID (21 chars)
  - short: Short ID, sortable (15 chars)
  - short-random: Short ID, random first (15 chars)
  - tiny: Tiny ID, sortable (10 chars)
  - tiny-random: Tiny ID, random first (10 chars)"
  (pcase altodo-insert-id-format
    ('uuid (altodo--generate-uuidv7))
    ('base62 (altodo--uuid-to-base62 (altodo--generate-uuidv7)))
    ('short (altodo--generate-short-id-sortable))
    ('short-random (altodo--generate-short-id-random))
    ('tiny (altodo--generate-tiny-id-sortable))
    ('tiny-random (altodo--generate-tiny-id-random))
    (_ (altodo--generate-tiny-id-random))))

(defun altodo-insert-id ()
  "Insert #id: tag with generated ID at the end of current line."
  (interactive)
  (if (or (altodo--task-p) (altodo--comment-p))
      (progn
        (save-excursion
          (end-of-line)
          (unless (looking-back " " 1)
            (insert " "))
          (insert "#id:" (altodo--generate-id)))
        (message "Inserted #id tag"))
    (message "Not on a task or comment line")))

;; Dependency checking functions

(defvar-local altodo--id-index nil
  "The table of the #id tags of the buffer, as (KEY . TABLE), or nil.
KEY says which state of the buffer TABLE is made for, see
`altodo--id-index'.")

(defun altodo--id-key (id)
  "Return the key of ID in the table of `altodo--id-index'.
The search for a tag follows `case-fold-search', so does the key."
  (if case-fold-search (downcase id) id))

(defun altodo--id-index ()
  "Return the table from the key of an #id value to the end of its first tag.
Searching the whole buffer for each #dep value made the fontification of a
file with many dependencies slow.  The table is made again only when the
text of the buffer changes: a change of text properties, which the
fontification makes, does not change it."
  (let ((key (list (buffer-chars-modified-tick) (point-min) (point-max)
                   case-fold-search)))
    (unless (equal (car altodo--id-index) key)
      (let ((table (make-hash-table :test 'equal)))
        (save-excursion
          (goto-char (point-min))
          ;; A tag ends with a space, a tab or the end of the line.  A tag
          ;; inside another one (`#id:a#id:b ') is found by the next search.
          (while (re-search-forward
                  "#id:\\([^[:space:]]+\\)\\(?:[ \t]\\|$\\)" nil t)
            (let ((id-key (altodo--id-key (match-string-no-properties 1))))
              (unless (gethash id-key table)
                (puthash id-key (match-end 0) table)))
            (goto-char (1+ (match-beginning 0)))))
        (setq altodo--id-index (cons key table))))
    (cdr altodo--id-index)))

(defun altodo--id-position (id)
  "Return the end of the first tag #id:ID in the buffer, or nil."
  (gethash (altodo--id-key id) (altodo--id-index)))

(defun altodo--find-task-by-id (id)
  "Find task with #id:ID and return its state.
Returns nil if not found, or state character (x, @, w, ~, or space) if found."
  (let ((pos (altodo--id-position id)))
    (when pos
      (save-excursion
        (goto-char pos)
        (beginning-of-line)
        (when (looking-at altodo-task-regex)
          (altodo--normalize-state (match-string 2)))))))

(defun altodo--task-is-completed (state)
  "Check if task STATE is completed (x or ~).
Returns t if completed, nil otherwise."
  (or (string= state altodo-state-done)
      (string= state altodo-state-cancelled)))

(defun altodo--get-task-id (pos)
  "Get #id: value of task at POS.  Return nil if no #id: tag."
  (save-excursion
    (goto-char pos)
    (beginning-of-line)
    (when (re-search-forward "#id:\\([^[:space:]]+\\)" (line-end-position) t)
      (match-string 1))))

(defun altodo--get-task-deps (pos)
  "Get list of #dep: values from task at POS."
  (save-excursion
    (goto-char pos)
    (beginning-of-line)
    (let ((deps '())
          (line-end (line-end-position)))
      (while (re-search-forward "\\(?:^\\|[ \t]\\)#dep:\\([^[:space:]]+\\)"
                                line-end t)
        (push (match-string 1) deps))
      (nreverse deps))))

(defun altodo--check-circular-dependency (id &optional visited)
  "Check whether ID is in a circular dependency.
VISITED is a list of IDs already visited in the dependency chain.
Call it inside (catch \\='circular ...): when a circle is found it throws
`circular' with the value `circular'.  Otherwise it returns nil."
  ;; Strip text properties for comparison
  (let ((id-clean (substring-no-properties id)))
    (when (cl-some (lambda (v) (string= id-clean (substring-no-properties v))) visited)
      (throw 'circular 'circular))
    (let ((new-visited (cons id-clean visited))
          (pos (altodo--id-position id-clean)))
      (when pos
        (dolist (dep (altodo--get-task-deps pos))
          (altodo--check-circular-dependency dep new-visited))))))

(defun altodo--check-all-deps-completed (deps)
  "Check if all dependencies in DEPS list are completed.
Returns:
  \\='circular - if circular dependency detected
  \\='blocked  - if any dependency is not completed
  \\='ready    - if all dependencies are completed or not found"
  (catch 'circular
    (let ((current-id (altodo--get-task-id (point))))
      (when current-id
        (dolist (dep deps)
          (when (altodo--check-circular-dependency dep (list current-id))
            (throw 'circular 'circular)))))
    (catch 'blocked
      (dolist (dep deps)
        (let ((state (altodo--find-task-by-id dep)))
          (when (and state (not (altodo--task-is-completed state)))
            (throw 'blocked 'blocked))))
      'ready)))

;; Simplified helper function for bracket state
(defun altodo--normalize-state (state-str)
  "Normalize task state string STATE-STR, treating space as empty.
Return normalized state string."
  (if (or (null state-str) (string= state-str " ") (string= state-str ""))
      altodo-state-open
    state-str))

;; Helper function to trim whitespace
;; Helper function for task state faces
(defun altodo--get-state-face (state)
  "Get face for task state.
STATE should be one of the altodo-state-* constants or empty string.
Returns face symbol."
  (unless (stringp state)
    (error "State must be a string, got %s" (type-of state)))
  (cond
   ((string= state altodo-state-done) 'altodo-task-done-face)
   ((string= state altodo-state-progress) 'altodo--task-progress-face)
   ((string= state altodo-state-waiting) 'altodo-task-waiting-face)
   ((string= state altodo-state-cancelled) 'altodo-task-cancelled-face)
   (t 'altodo-task-open-face)))


;;; ============================================================================
;;; Date-based face functions
;;; ============================================================================

(defun altodo--format-to-regex (format-str)
  "Convert the `format-time-string' format FORMAT-STR to regex.
Returns (regex-parse regex-match year-idx month-idx day-idx).
regex-parse: with capture groups for parsing
regex-match: without capture groups for font-lock matching"
  (let ((pos 0)
        (group-count 0)
        (regex-parse "")
        (regex-match "")
        (year-idx nil)
        (month-idx nil)
        (day-idx nil))
    ;; Literal text between specifiers is quoted, and group numbers follow
    ;; the order in which the specifiers appear in FORMAT-STR.
    (while (string-match "%[Ymd]" format-str pos)
      (let* ((spec (aref format-str (1+ (match-beginning 0))))
             (literal (regexp-quote
                       (substring format-str pos (match-beginning 0))))
             (digits (if (eq spec ?Y) "[0-9]\\{4\\}" "[0-9]\\{2\\}")))
        (setq group-count (1+ group-count))
        (pcase spec
          (?Y (setq year-idx group-count))
          (?m (setq month-idx group-count))
          (?d (setq day-idx group-count)))
        (setq regex-parse (concat regex-parse literal "\\(" digits "\\)")
              regex-match (concat regex-match literal "\\(?:" digits "\\)")
              pos (match-end 0))))
    (let ((tail (regexp-quote (substring format-str pos))))
      (list (concat regex-parse tail) (concat regex-match tail)
            year-idx month-idx day-idx))))

(defun altodo--normalize-date-string (date-str)
  "Return DATE-STR in YYYY-MM-DD form, or nil if it cannot be parsed.
DATE-STR is written in the format of `altodo-date-format'."
  (let ((regex-info (altodo--date-regex-info)))
    (when (string-match (nth 0 regex-info) date-str)
      (format "%s-%s-%s"
              (match-string (nth 2 regex-info) date-str)
              (match-string (nth 3 regex-info) date-str)
              (match-string (nth 4 regex-info) date-str)))))

(defun altodo--date-regex-info ()
  "Return date regex info (regex-parse regex-match year-idx month-idx day-idx)."
  (if altodo-date-format
      (altodo--format-to-regex altodo-date-format)
    '("\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)"
      "\\(?:[0-9]\\{4\\}\\)-\\(?:[0-9]\\{2\\}\\)-\\(?:[0-9]\\{2\\}\\)"
      1 2 3)))

(defun altodo--date-regex-match ()
  "Return date regex for matching (for font-lock, without capture groups)."
  (nth 1 (altodo--date-regex-info)))

(defun altodo--due-date-regex (&optional date-regex)
  "Return the regexp of the due date \"-> DATE\", with the date in group 1.
The arrow needs a space or the beginning of the line before it, and the date
a space or the end of the line after it.  DATE-REGEX is the regexp of the
date without groups; by default it is the date format in use."
  (concat "\\(?:^\\| \\)-> \\(" (or date-regex (altodo--date-regex-match))
          "\\)\\(?: \\|$\\)"))

(defun altodo--start-date-regex (&optional date-regex)
  "Return the regexp of the start date \"DATE ->\", with the date in group 1.
The date needs a space or the beginning of the line before it, and the arrow
a space or the end of the line after it.  DATE-REGEX is as for
`altodo--due-date-regex\'."
  (concat "\\(?:^\\| \\)\\(" (or date-regex (altodo--date-regex-match))
          "\\) ->\\(?: \\|$\\)"))

(defun altodo--date-line-p ()
  "Return non-nil if dates are highlighted on the current line.
Dates are highlighted on task lines, `///' comment lines, and headings.
They are not recognized in a multi-line comment or a fenced code block."
  (save-excursion
    (beginning-of-line)
    (let ((case-fold-search nil))
      (and (not (altodo--in-fenced-code-block-p))
           (or (looking-at altodo-task-regex)
               (looking-at altodo-comment-regex)
               (looking-at "^ \\{0,3\\}#+[ \t]+")
               (altodo--line-heading-p))
           t))))

(defun altodo--filter-date-line-p ()
  "Return non-nil if dates are matched by filters on the current line.
Filter date conditions target task lines and `///' comment lines only."
  (or (altodo--task-p) (altodo--comment-p)))

(defun altodo--in-inline-code-p (position)
  "Return non-nil if POSITION is in an inline code span of Markdown.
Inline code disables the syntax of altodo.  The span has already got its
face from `markdown-mode' when the matchers of altodo run."
  (let ((face (get-text-property position 'face)))
    (if (listp face)
        (memq 'markdown-inline-code-face face)
      (eq face 'markdown-inline-code-face))))

(defun altodo--inline-line-p (&optional multiline)
  "Return non-nil if the current line can have tags, persons and dates.
These lines are task lines, `///' lines and headings.  With MULTILINE, a
multi-line comment line is one too."
  (save-excursion
    (beginning-of-line)
    (or (looking-at altodo-task-regex)
        (looking-at altodo-comment-regex)
        (looking-at "^ \\{0,3\\}#+[ \t]")
        (and multiline (altodo--multiline-comment-p))
        (altodo--line-heading-p))))

(defun altodo--search-date (regex limit)
  "Search REGEX forward up to LIMIT on the lines where dates are recognized.
A match on another line is skipped.  Return non-nil if a match is found, with
the match data set."
  (let ((found nil))
    (while (and (not found) (re-search-forward regex limit t))
      (when (save-match-data
              (save-excursion
                (goto-char (match-beginning 0))
                (and (altodo--date-line-p)
                     (not (altodo--in-inline-code-p (point))))))
        (setq found t)))
    found))

(defun altodo--valid-date-p (year month day)
  "Return non-nil if YEAR, MONTH and DAY are a date that exists.
YEAR is 1 to 9999."
  (and (<= 1 year 9999)
       (<= 1 month 12)
       (<= 1 day (if (= month 2)
                     (if (and (zerop (% year 4))
                              (or (/= 0 (% year 100)) (zerop (% year 400))))
                         29
                       28)
                   (aref [31 28 31 30 31 30 31 31 30 31 30 31] (1- month))))))

(defun altodo--parse-date (date-str)
  "Parse date string DATE-STR and return time value.
Return time value (for use with encode-time/decode-time), or nil if parsing
fails or the date does not exist (such as 2026-02-30)."
  (condition-case nil
      (let* ((regex-info (altodo--date-regex-info))
             (regex (nth 0 regex-info))
             (year-idx (nth 2 regex-info))
             (month-idx (nth 3 regex-info))
             (day-idx (nth 4 regex-info)))
        (when (string-match regex date-str)
          (let ((year (string-to-number (match-string year-idx date-str)))
                (month (string-to-number (match-string month-idx date-str)))
                (day (string-to-number (match-string day-idx date-str))))
            (altodo--encode-date year month day))))
    (error nil)))

(defun altodo--encode-date (year month day)
  "Return the time value of 00:00 on the date YEAR, MONTH and DAY.
Return nil if the date does not exist."
  (when (altodo--valid-date-p year month day)
    ;; DST -1: let the system decide, so that midnight stays 00:00 in summer
    ;; time (nil would mean standard time, 01:00 in summer).
    (encode-time (list 0 0 0 day month year nil -1 nil))))

(defun altodo--parse-normalized-date (date-str)
  "Parse DATE-STR written as YYYY-MM-DD, whatever `altodo-date-format' is.
That is the form `altodo--line-due-date-value' returns.  Return a time value,
or nil if DATE-STR is not a date that exists."
  (when (string-match "\\`\\([0-9]+\\)-\\([0-9]+\\)-\\([0-9]+\\)\\'" date-str)
    (altodo--encode-date (string-to-number (match-string 1 date-str))
                         (string-to-number (match-string 2 date-str))
                         (string-to-number (match-string 3 date-str)))))

(defun altodo--today-start ()
  "Return today\\='s start time (00:00:00) in local timezone.
Returns time value."
  (let ((today-decoded (decode-time (current-time))))
    (encode-time (list 0 0 0
                       (nth 3 today-decoded)
                       (nth 4 today-decoded)
                       (nth 5 today-decoded)
                       nil -1 nil))))

(defun altodo--days-diff (date-time)
  "Calculate days difference between DATE-TIME and today.
Positive means future, negative means past.
Counts calendar days in the local time zone, so a day of 23 or 25 hours
at the switch of summer time still counts as one day.
Returns number (float)."
  (float (- (time-to-days date-time)
            (time-to-days (altodo--today-start)))))

(defun altodo--determine-start-date-face (date-str)
  "Determine face for start date DATE-STR.
Returns yellow if started, blue if not yet started.
Returns face symbol."
  (let ((date-time (altodo--parse-date date-str)))
    (if (and date-time (<= (altodo--days-diff date-time) 0))
        'altodo-date-start-active-face
      'altodo-date-face)))

(defun altodo--determine-due-date-face (date-str)
  "Determine face for due date DATE-STR.
Returns appropriate face based on how close the deadline is.
Returns face symbol."
  (let ((date-time (altodo--parse-date date-str)))
    (if (not date-time)
        'altodo-date-face
      (let ((days-diff (altodo--days-diff date-time)))
        (cond
         ((< days-diff 0) 'altodo-date-due-overdue-face)
         ((< days-diff 1) 'altodo-date-due-today-face)
         ((<= days-diff 3) 'altodo-date-due-soon-face)
         (t 'altodo-date-face))))))

(defun altodo--start-date-matcher (limit)
  "Match start dates (DATE ->) up to LIMIT.
Requires exactly one space before ->, and space or end-of-line after ->."
  (altodo--search-date (altodo--start-date-regex) limit))

(defun altodo--due-date-matcher (limit)
  "Match due dates (-> DATE) up to LIMIT.
Requires exactly one space before and after ->, or end-of-line after DATE."
  (altodo--search-date (altodo--due-date-regex) limit))

(defun altodo--arrow-matcher (limit)
  "Match arrows (->) up to LIMIT.
Requires exactly one space before ->, and space or end-of-line after ->.
Matches \\='DATE -> DATE\\=', \\='DATE -> \\=', or \\=' -> DATE\\=' pattern.
Does NOT match bare \\='->\\=' without dates."
  (let ((date-regex (altodo--date-regex-match)))
    (altodo--search-date
     (concat "\\(" date-regex " " (regexp-quote "->") "\\|" (regexp-quote "->") " " date-regex "\\)")
     limit)))


(defun altodo--tag-matcher (limit)
  "Match tags on task/comment/multiline-comment lines only up to LIMIT.
A candidate on a line that cannot have tags is skipped.  The number of the
skipped candidates is not limited: each search moves point forward."
  (let ((found nil))
    (while (and (not found)
                (< (point) limit)
                (re-search-forward
                 "\\(?:^\\|[ \t]\\)\\(#[a-zA-Z0-9_-]+\\)" limit t))
      (let ((tag-start (match-beginning 1))
            (tag-end (match-end 1)))
        (setq found (save-match-data
                      (and (altodo--tag-end-ok-p tag-end)
                           (altodo--inline-line-p t)
                           (not (altodo--in-inline-code-p tag-start))
                           t)))))
    found))

(defun altodo--tag-with-value-matcher (limit)
  "Match tags with values on task/comment/multiline-comment lines up to LIMIT.
A candidate on a line that cannot have tags is skipped, without a limit on
their number."
  (let ((found nil))
    (while (and (not found)
                (< (point) limit)
                (re-search-forward
                 altodo-tag-with-value-regex limit t))
      (let ((tag-start (match-beginning 1))
            (val-end (match-end 2)))
        (setq found (save-match-data
                      (and (altodo--tag-end-ok-p val-end)
                           (altodo--inline-line-p t)
                           (not (altodo--in-inline-code-p tag-start))
                           t)))))
    found))

(defun altodo--dep-tag-matcher (limit)
  "Match #dep: tags and determine their state (blocked/ready/error) up to LIMIT.
Applies face to the tag name (#dep:) and value separately."
  ;; One search is enough: font-lock calls the matcher again after a match.
  ;; A loop that repeated a failed search made the fontification of a region
  ;; without #dep: 1000 times slower.
  (when (and (< (point) limit)
             (re-search-forward "\\(?:^\\|[ \t]\\)#dep:\\([^[:space:]]+\\)" limit t))
    (let* ((value-start (match-beginning 1))
           (value-end (match-end 1))
           (line-start (save-excursion (beginning-of-line) (point)))
           (deps (altodo--get-task-deps line-start))
           (status (altodo--check-all-deps-completed deps)))
      ;; Set match data for the value part only
      (set-match-data (list value-start value-end value-start value-end))
      (put-text-property value-start value-end 'altodo-dep-status status)
      t)))

(defun altodo--dep-blocked-text-matcher (limit)
  "Match task text with blocked dependencies up to LIMIT."
  (catch 'found
    (let ((start (point)))
      ;; Search the #dep tags, not every task line: most lines have none.
      (while (re-search-forward "\\(?:^\\|[ \t]\\)#dep:" limit t)
        (let ((line-start (line-beginning-position)))
          (goto-char line-start)
          (when (and (>= line-start start)
                     (looking-at "^[ ]*\\[.\\][ ]*\\(.*\\)$")
                     (<= (match-end 0) limit))
            (let ((text-start (match-beginning 1))
                  (text-end (match-end 1))
                  (deps (altodo--get-task-deps line-start)))
              (when (eq (altodo--check-all-deps-completed deps) 'blocked)
                (set-match-data (list text-start text-end text-start text-end))
                (goto-char text-end)
                (throw 'found t))))
          ;; This line is judged: go to the next one.
          (forward-line 1))))
    nil))

(defun altodo--special-tag-matcher (limit)
  "Match special tags up to LIMIT.
The name must be the whole tag name: `#idea' is not the tag `#id'."
  (let ((found nil))
    (while (and (not found)
                (re-search-forward altodo-special-tag-regex limit t))
      (let ((next (char-after (match-end 1))))
        (when (or (null next) (memq next '(?\s ?\t ?\n ?:)))
          (setq found t))))
    found))

(defun altodo--is-valid-person-tag-position (match-start)
  "Check if MATCH-START is a valid position for a person tag.
Returns t if:
  - @ is at line start, or
  - @ is preceded by whitespace
  - @ is not in a URL"
  (let* ((prev-char (char-before match-start))
         (face-at-point (get-text-property match-start 'face))
         (face-list (if (listp face-at-point) face-at-point (list face-at-point))))
    (and (not (memq 'markdown-url-face face-list))
         (not (memq 'markdown-plain-url-face face-list))
         (or (not prev-char)
             (memq prev-char '(?\s ?\t ?\n))))))

(defun altodo--person-tag-matcher (limit)
  "Match @person tags up to LIMIT.
Only matches @ when preceded by whitespace or at beginning of line.
Skips @ in URLs (where markdown-url-face or markdown-plain-url-face is applied).
The number of the skipped candidates is not limited."
  (let ((regex (altodo--person-tag-regex))
        (found nil))
    (while (and (not found)
                (< (point) limit)
                (re-search-forward regex limit t))
      (let ((match-start (match-beginning 0))
            (match-end (match-end 0)))
        (when (and (altodo--is-valid-person-tag-position match-start)
                   (save-match-data (altodo--inline-line-p))
                   (not (altodo--in-inline-code-p match-start)))
          (set-match-data (list match-start match-end match-start match-end))
          (setq found t))))
    found))

(defun altodo--due-overdue-severe-text-matcher (limit)
  "Match task lines with severely overdue due dates (3+ days) up to LIMIT."
  (catch 'found
    (while (and (< (point) limit) (not (eobp)))
      (if (re-search-forward "^[ ]*\\[.\\][ ]*\\(.*\\)$" limit t)
          (let ((line-text (match-string 1))
                (text-start (match-beginning 1))
                (text-end (match-end 1)))
            ;; Check for valid format: " -> DATE"
            (if (string-match (altodo--due-date-regex) line-text)
                (let ((due-time (altodo--parse-date (match-string 1 line-text))))
                  (if (and due-time (< (altodo--days-diff due-time) -2))
                      (progn
                        (set-match-data (list text-start text-end text-start text-end))
                        (throw 'found t))
                    (goto-char (1+ text-end))))
              (goto-char (1+ text-end))))
        (goto-char limit)))
    nil))

(defun altodo--start-not-yet-text-matcher (limit)
  "Match task lines with start date in the future (not yet started) up to LIMIT."
  (catch 'found
    (while (and (< (point) limit) (not (eobp)))
      (if (re-search-forward "^[ ]*\\[.\\][ ]*" limit t)
          (let ((text-start (point))
                (line-end (line-end-position)))
            ;; The space before the date may be the one after the bracket.
            (goto-char (line-beginning-position))
            ;; Search for "DATE -> " or "DATE ->" pattern anywhere in the line
            (if (re-search-forward (altodo--start-date-regex) line-end t)
                (let ((start-time (altodo--parse-date (match-string 1))))
                  (if (and start-time (> (altodo--days-diff start-time) 0))
                      (progn
                        (set-match-data (list text-start line-end text-start line-end))
                        (goto-char (1+ line-end))
                        (throw 'found t))
                    (goto-char (1+ line-end))))
              (goto-char (1+ line-end))))
        (goto-char limit)))
    nil))

;;; ============================================================================
;;; End of Date-based face functions
;;; ============================================================================

;;; Cache of the inline code spans

;; `markdown-inline-code-at-pos' searches the code spans from the start of the
;; text block (the lines up to a blank line) to the candidate, for each
;; candidate of the italic and bold matchers.  A file of tasks has few blank
;; lines, so the time of the fontification grows with the square of the length
;; of a block (T20261026-3).  While the text does not change, the spans of a
;; block are searched once, and the search goes on from where it stopped.

(cl-defstruct (altodo--code-scan (:constructor altodo--make-code-scan)
                                 (:copier nil))
  "Search of the inline code spans of a text block.
TICK is `buffer-chars-modified-tick' when the search began.  START and END
are the bounds of the block.  SPANS are the spans found so far, the last one
first, each as (BEGIN END . MATCH-DATA).  RESUME is where `markdown-match-code'
goes on, and MATCH-DATA the match data it left.  DONE is non-nil after the
last span."
  tick start end spans resume match-data done)

(defvar-local altodo--inline-code-scan nil
  "The `altodo--code-scan' of the last text block searched, or nil.")

(defvar altodo--inline-code-original nil
  "The `markdown-inline-code-at-pos' that the cache replaces, or nil.
It is non-nil while `altodo--call-with-inline-code-cache' is running.")

(defun altodo--inline-code-block-usable-p (start end)
  "Return non-nil if the code spans of the block START to END can be kept.
The search depends on the comments and the fenced code blocks, which are text
properties.  So a block with a comment or a fence is left to `markdown-mode',
and so is a block that is not propertized yet: the properties are being
made."
  (and (boundp 'syntax-propertize--done)
       (>= syntax-propertize--done end)
       (save-excursion
         (goto-char start)
         (not (re-search-forward "<!--\\|```\\|~~~" end t)))))

(defun altodo--inline-code-scan-for (pos)
  "Return the `altodo--code-scan' of the text block of POS, or nil.
Return nil if the block cannot be kept, see
`altodo--inline-code-block-usable-p'."
  (let ((tick (buffer-chars-modified-tick))
        (scan altodo--inline-code-scan))
    (unless (and scan
                 (eql (altodo--code-scan-tick scan) tick)
                 (< (altodo--code-scan-start scan) pos)
                 (< pos (altodo--code-scan-end scan)))
      ;; The same movements as `markdown-inline-code-at-pos'.
      (setq scan
            (save-excursion
              (goto-char pos)
              (let* ((end (progn (markdown-end-of-text-block) (point)))
                     (start (progn (markdown-beginning-of-text-block) (point))))
                (cond
                 ((and scan
                       (eql (altodo--code-scan-tick scan) tick)
                       (eql (altodo--code-scan-start scan) start)
                       (eql (altodo--code-scan-end scan) end))
                  scan)
                 ((altodo--inline-code-block-usable-p start end)
                  (altodo--make-code-scan :tick tick :start start :end end
                                          :resume start))))))
      (setq altodo--inline-code-scan scan))
    scan))

(defun altodo--inline-code-span-begin (match-data)
  "Return where the code span of MATCH-DATA begins.
That is the start of the backquotes, or of the code itself if the match
begins with something else, as `markdown-inline-code-at-pos' decides."
  (if (eq (char-after (nth 0 match-data)) ?`)
      (nth 0 match-data)
    (nth 2 match-data)))

(defun altodo--inline-code-span-at (scan pos)
  "Return the span of SCAN that decides the code at POS, or nil.
It is the first span that ends at POS or after it, as (BEGIN END .
MATCH-DATA).  If there is none, but there were spans, it is the last match of
`markdown-match-code' that was rejected, as in `markdown-mode'.  The search
of SCAN goes on as far as it needs."
  (let ((spans (altodo--code-scan-spans scan))
        (found nil))
    ;; The last span is first: go back to the oldest one that ends at POS or
    ;; after it.
    (while (and spans (>= (cadr (car spans)) pos))
      (setq found (car spans)
            spans (cdr spans)))
    (unless (or found (altodo--code-scan-done scan))
      (save-excursion
        (save-match-data
          (goto-char (altodo--code-scan-resume scan))
          (while (and (not found) (not (altodo--code-scan-done scan)))
            (set-match-data (altodo--code-scan-match-data scan))
            (if (markdown-match-code (altodo--code-scan-end scan))
                (let ((span (cons (altodo--inline-code-span-begin (match-data t))
                                  (cons (match-end 0) (match-data t)))))
                  (push span (altodo--code-scan-spans scan))
                  (setf (altodo--code-scan-resume scan) (point))
                  (when (>= (cadr span) pos)
                    (setq found span)))
              (setf (altodo--code-scan-done scan) t))
            (setf (altodo--code-scan-match-data scan) (match-data t))))))
    (or found
        ;; No span ends after POS: `markdown-mode' tests the match data that
        ;; the last search left, even if it was rejected.
        (let ((match-data (altodo--code-scan-match-data scan)))
          (when (and (altodo--code-scan-spans scan) match-data)
            (cons (altodo--inline-code-span-begin match-data)
                  (cons (nth 1 match-data) match-data)))))))

(defun altodo--inline-code-at-pos (pos &rest args)
  "Return non-nil if there is an inline code span at POS.
This replaces `markdown-inline-code-at-pos' (called with POS and ARGS when
the block cannot be kept) while altodo fontifies, and gives the same result
and match data, without searching the block again."
  (let ((scan (altodo--inline-code-scan-for pos)))
    (if (not scan)
        (apply altodo--inline-code-original pos args)
      (let ((span (altodo--inline-code-span-at scan pos)))
        (when (and span (<= (car span) pos) (> (cadr span) pos))
          (set-match-data (cddr span))
          t)))))

(defun altodo--call-with-inline-code-cache (function)
  "Call FUNCTION with the cache of the inline code spans, if it is enabled.
The cache replaces `markdown-inline-code-at-pos' only during the call, so
loading this file does not change `markdown-mode' for other buffers."
  (if (or (not altodo-inline-code-cache) altodo--inline-code-original)
      (funcall function)
    (let ((altodo--inline-code-original
           (symbol-function 'markdown-inline-code-at-pos)))
      (cl-letf (((symbol-function 'markdown-inline-code-at-pos)
                 #'altodo--inline-code-at-pos))
        (funcall function)))))

(defun altodo--restore-code-block-faces (beg end)
  "Restore markdown faces in fenced code blocks between BEG and END.
Overwrites altodo faces with markdown-pre-face and markdown-code-face.
Only targets fenced code blocks (``` or ~~~), not indented code blocks."
  (save-excursion
    (goto-char beg)
    (while (< (point) end)
      (when (or (get-text-property (point) 'markdown-gfm-code)
                (get-text-property (point) 'markdown-fenced-code))
        (put-text-property (line-beginning-position) (line-end-position)
                           'face '(markdown-pre-face markdown-code-face)))
      (forward-line 1))))

;; Font-lock keywords for altodo-mode
(defun altodo-font-lock-keywords ()
  "Generate font lock keywords for altodo-mode.
Processing order: brackets -> base text -> tags/dates -> emphasis/flags ->
priority.
Flags override tags to ensure consistent highlighting."
  `(
    ;; ========================================
    ;; Layer 1: task brackets
    ;; ========================================

    ;; 1. Task brackets and the state character
    ("^[ ]*\\(\\[\\)\\(.\\)\\(\\]\\)"
     (1 'altodo-task-bracket-face t)
     (2 (let ((state-char (match-string 2)))
          (let ((blocked-p (save-match-data
                             (altodo--is-seq-tasks-child-blocked-p))))
            (if blocked-p
                'altodo-dep-blocked-text-face
              (altodo--get-state-face (altodo--normalize-state state-char)))))
        t)
     (3 'altodo-task-bracket-face t))

    ;; ========================================
    ;; Layer 2: base (the whole text) - wide ranges
    ;; ========================================

    ;; 2.5. Text of a blocked seq-tasks child (processed first)
    ("^[ ]*\\[ \\][ ]*\\(.*\\)$" .
     (1 (let ((blocked-p (save-match-data
                           (altodo--is-seq-tasks-child-blocked-p))))
          (if blocked-p
              'altodo-task-waiting-text-face
            nil))
        append))

    ;; 2. Text of an open task (processed after 2.5)
    ("^[ ]*\\[ \\][ ]*\\(.*\\)$" .
     (1 'altodo-task-open-text-face append))

    ;; 3. Text of a waiting task
    (,(format "^[ ]*\\[%s\\][ ]*\\(.*\\)$" (regexp-quote altodo-state-waiting)) .
     (1 'altodo-task-waiting-text-face append))

    ;; 4. Text of a task in progress
    (,(format "^[ ]*\\[%s\\][ ]*\\(.*\\)$" (regexp-quote altodo-state-progress)) .
     (1 'altodo--task-progress-text-face append))

    ;; ========================================
    ;; Layer 3: emphasis (text by date, text by flag, tags, dates)
    ;; Placed after the tags, so that it overrides them.
    ;; ========================================

    ;; 5. Text by date (changes the color of the whole text)
    (altodo--dep-blocked-text-matcher . (1 'altodo-dep-blocked-text-face prepend))
    (altodo--due-overdue-severe-text-matcher . (1 'altodo-due-overdue-severe-text-face prepend))
    (altodo--start-not-yet-text-matcher . (1 'altodo-start-not-yet-text-face prepend))

    ;; 6. Priority flags (3 levels)
    (,(format "^[ ]*\\[.\\][ ]*\\(?:%s \\)?\\(%s\\{3,\\}\\) \\(.*\\)" (regexp-quote altodo-flag-star) (regexp-quote altodo-flag-priority)) .
     ((1 'altodo-flag-priority3-face t)
      (2 'altodo-flag-priority3-text-face prepend)))

    (,(format "^[ ]*\\[.\\][ ]*\\(?:%s \\)?\\(%s\\{2\\}\\) \\(.*\\)" (regexp-quote altodo-flag-star) (regexp-quote altodo-flag-priority)) .
     ((1 'altodo-flag-priority2-face t)
      (2 'altodo-flag-priority2-text-face prepend)))

    (,(format "^[ ]*\\[.\\][ ]*\\(?:%s \\)?\\(%s\\) \\(.*\\)" (regexp-quote altodo-flag-star) (regexp-quote altodo-flag-priority)) .
     ((1 'altodo-flag-priority1-face t)
      (2 'altodo-flag-priority1-text-face prepend)))

    ;; 7. Star flag
    (,(format "^[ ]*\\[.\\][ ]*\\(?:%s+ \\)?\\(%s\\) \\(.*\\)" (regexp-quote altodo-flag-priority) (regexp-quote altodo-flag-star)) .
     ((1 'altodo-flag-star-face t)
      (2 'altodo-flag-star-text-face prepend)))

    ;; 8. Tags with a value - after the text by date and the flags
    (altodo--tag-with-value-matcher . ((1 'altodo-tag-face t)
                                       (2 'altodo-tag-value-face t)))

    ;; 9. Tags without a value - after the text by date and the flags
    (altodo--tag-matcher . (1 'altodo-tag-face t))

    ;; 10. @person - after the text by date and the flags
    (altodo--person-tag-matcher (0 'altodo-person-tag-face t))

    ;; 11. Special tags - after the text by date and the flags
    (altodo--special-tag-matcher . ((1 'altodo-special-tag-face t)
                                    (2 'altodo-tag-value-face t t)))

    ;; 12. Name part of #dep: - after the text by date and the flags
    ("\\(?:^\\|[ \t]\\)\\(#dep:\\)" . (1 'altodo-special-tag-face t))

    ;; 13. Value part of #dep: - after the text by date and the flags
    (altodo--dep-tag-matcher .
     (0 (let ((status (get-text-property (match-beginning 0) 'altodo-dep-status)))
          (cond
           ((eq status 'circular) 'altodo-dep-error-tag-face)
           ((eq status 'blocked) 'altodo-dep-blocked-tag-face)
           ((eq status 'ready) 'altodo-dep-ready-tag-face)
           (t 'altodo-tag-value-face)))
        t))

    ;; 14. Date arrow (before the dates, so that the arrow is processed first)
    (altodo--arrow-matcher . (0 'altodo-date-arrow-face t))

    ;; 15. Start date (after the flags, to override the text by flag)
    (altodo--start-date-matcher . (1 (altodo--determine-start-date-face (match-string 1)) t))

    ;; 16. Due date (after the flags, to override the text by flag)
    (altodo--due-date-matcher . (1 (altodo--determine-due-date-face (match-string 1)) t))

    ;; ========================================
    ;; Layer 4: highest priority (whole comments, strike-through)
    ;; ========================================

    ;; 18. Multi-line comment
    (altodo--multiline-comment-matcher-new . (0 'altodo-multiline-comment-face prepend))

    ;; 19. List in a multi-line comment
    (altodo--multiline-comment-list-matcher .
     ((1 'altodo-multiline-comment-list-marker-face prepend)
      (2 'altodo-multiline-comment-list-text-face prepend)))

    ;; 20. Whole single-line comment
    (,(format "^\\([ \t]*\\)\\(%s\\) \\(.*\\)$" (regexp-quote altodo-comment-marker)) .
     ((1 'altodo-comment-face prepend)
      (2 'altodo-comment-face prepend)
      (3 'altodo-comment-face prepend)))

    ;; 20.5. Flags of a `///' line.  After the comment face, so that the
    ;; flag face replaces it.
    (,(format "^[ \t]*%s \\(?:%s \\)?\\(%s\\{3,\\}\\) " (regexp-quote altodo-comment-marker) (regexp-quote altodo-flag-star) (regexp-quote altodo-flag-priority)) .
     (1 'altodo-flag-priority3-face t))
    (,(format "^[ \t]*%s \\(?:%s \\)?\\(%s\\{2\\}\\) " (regexp-quote altodo-comment-marker) (regexp-quote altodo-flag-star) (regexp-quote altodo-flag-priority)) .
     (1 'altodo-flag-priority2-face t))
    (,(format "^[ \t]*%s \\(?:%s \\)?\\(%s\\) " (regexp-quote altodo-comment-marker) (regexp-quote altodo-flag-star) (regexp-quote altodo-flag-priority)) .
     (1 'altodo-flag-priority1-face t))
    (,(format "^[ \t]*%s \\(?:%s+ \\)?\\(%s\\) " (regexp-quote altodo-comment-marker) (regexp-quote altodo-flag-priority) (regexp-quote altodo-flag-star)) .
     (1 'altodo-flag-star-face t))

    ;; 21. Strike-through of done and cancelled tasks
    (,(format "^[ ]*\\[%s\\][ ]*\\(.*\\)$" (regexp-quote altodo-state-done)) .
     (1 'altodo-task-done-text-face t))
    (,(format "^[ ]*\\[%s\\][ ]*\\(.*\\)$" (regexp-quote altodo-state-cancelled)) .
     (1 'altodo-task-cancelled-text-face t))))

;;; Keymap

(defun altodo--task-or-comment-p ()
  "Return non-nil if the current line is a task or a `///' comment."
  (or (altodo--task-p) (altodo--comment-p)))

(defun altodo--task-comment-or-multiline-p ()
  "Return non-nil if the current line is a task, a comment or a multi-line comment."
  (or (altodo--task-p) (altodo--comment-p) (altodo--multiline-comment-p)))

(defun altodo--on-line (predicate command)
  "Return a command for COMMAND on the lines where PREDICATE is true.
On any other line, the command of the parent mode for the same key is used,
so a key keeps its Markdown meaning outside the tasks."
  (lambda ()
    (interactive)
    (if (funcall predicate)
        (call-interactively command)
      (altodo--call-parent-command (this-command-keys-vector)))))

(defvar-keymap altodo-mode-map
  :doc "Keymap for altodo-mode."
  :parent markdown-mode-map
  "TAB" #'altodo-indent-line
  "RET" #'altodo-enter
  "<backtab>" #'outline-cycle
  "C-c C-x" (altodo--on-line #'altodo--task-p #'altodo-toggle-task-state)
  "C-c C-t o" (altodo--on-line #'altodo--task-p #'altodo-set-task-open)
  "C-c C-t x" (altodo--on-line #'altodo--task-p #'altodo-set-task-done)
  "C-c C-t @" (altodo--on-line #'altodo--task-p #'altodo-set-task-progress)
  "C-c C-t w" (altodo--on-line #'altodo--task-p #'altodo-set-task-waiting)
  "C-c C-t ~" (altodo--on-line #'altodo--task-p #'altodo-set-task-cancelled)
  "C-c C-t d" (altodo--on-line #'altodo--task-p #'altodo-move-done-tasks-at-point)
  "C-c C-t D" (altodo--on-line #'altodo--task-p #'altodo-move-done-task-alone)
  "C-c C-a" (altodo--on-line #'altodo--task-or-comment-p #'altodo-add-task)
  "M-RET" (altodo--on-line #'altodo--task-or-comment-p #'altodo-add-subtask)
  "C-c C-m" (altodo--on-line #'altodo--task-or-comment-p #'altodo-start-multiline-comment)
  "C-c C-s" (altodo--on-line #'altodo--task-or-comment-p #'altodo-toggle-star-flag)
  "C-c C-f 1" (altodo--on-line #'altodo--task-or-comment-p #'altodo-set-priority-1)
  "C-c C-f 2" (altodo--on-line #'altodo--task-or-comment-p #'altodo-set-priority-2)
  "C-c C-f 3" (altodo--on-line #'altodo--task-or-comment-p #'altodo-set-priority-3)
  "C-c C-e d" (altodo--on-line #'altodo--task-or-comment-p #'altodo-select-due-calendar)
  "C-c C-e s" (altodo--on-line #'altodo--task-or-comment-p #'altodo-select-start-calendar)
  "C-c C-i" (altodo--on-line #'altodo--task-or-comment-p #'altodo-insert-id)
  "M-<right>" (altodo--on-line #'altodo--task-comment-or-multiline-p #'altodo-indent-increase)
  "M-<left>" (altodo--on-line #'altodo--task-comment-or-multiline-p #'altodo-indent-decrease)
  "C-c C-v f c" #'altodo-filter-clear
  "C-c C-v s t" #'altodo-sidebar-toggle
  "C-c C-v s r" #'altodo-sidebar-refresh
  "C-c C-j" (altodo--on-line #'altodo--task-or-comment-p #'altodo-goto-dependency))

;;; Wiki Links

(defun altodo--wiki-link-search-types ()
  "Return active wiki-link search types from `markdown-mode' options."
  (let ((ret (and (bound-and-true-p markdown-wiki-link-search-type)
                  (cl-copy-list markdown-wiki-link-search-type))))
    (when (and (bound-and-true-p markdown-wiki-link-search-subdirectories)
               (not (memq 'sub-directories ret)))
      (push 'sub-directories ret))
    (when (and (bound-and-true-p markdown-wiki-link-search-parent-directories)
               (not (memq 'parent-directories ret)))
      (push 'parent-directories ret))
    ret))

(defun altodo--resolve-wiki-link-path (name directory search-types)
  "Resolve wiki link NAME relative to DIRECTORY using SEARCH-TYPES.
Unlike `markdown-convert-wiki-link-to-filename', this keeps NAME as written
without appending `.altodo'.  When NAME is relative and does not exist under
DIRECTORY, SEARCH-TYPES (`sub-directories', `parent-directories', `project')
are searched in the same order as `markdown-mode'."
  (save-match-data
    (cond
     ((or (null directory)
          (string-empty-p name)
          (file-name-absolute-p name)
          (file-exists-p (expand-file-name name directory)))
      name)
     ((and (memq 'sub-directories search-types)
           (file-directory-p directory)
           (string= name (file-name-nondirectory name))
           (car (directory-files-recursively
                 directory (concat "\\`" (regexp-quote name) "\\'")))))
     ((and (memq 'parent-directories search-types)
           (let ((dir (locate-dominating-file directory name)))
             (when dir
               (expand-file-name name dir)))))
     ((and (memq 'project search-types)
           (string= name (file-name-nondirectory name))
           (fboundp 'markdown--project-root)
           (let ((root (markdown--project-root)))
             (when (and root (file-directory-p root))
               (car (directory-files-recursively
                     root (concat "\\`" (regexp-quote name) "\\'")))))))
     (t name))))

(defun altodo--convert-wiki-link-to-filename (orig-fun name)
  "Convert wiki link NAME to a filename without appending `.altodo'.
Active only in `altodo-mode' buffers; otherwise delegate to ORIG-FUN."
  (if (not (derived-mode-p 'altodo-mode))
      (funcall orig-fun name)
    (altodo--resolve-wiki-link-path
     name
     (when buffer-file-name
       (file-name-directory buffer-file-name))
     (altodo--wiki-link-search-types))))

(defun altodo--follow-wiki-link (orig-fun name &optional other)
  "Follow wiki link NAME in `altodo-mode' without forcing `markdown-mode'.
When OTHER is non-nil, open the target file in another window.
Outside `altodo-mode', delegate to ORIG-FUN."
  (if (not (derived-mode-p 'altodo-mode))
      (funcall orig-fun name other)
    (let ((filename (markdown-convert-wiki-link-to-filename name))
          (wp (when buffer-file-name
                (file-name-directory buffer-file-name))))
      (if (not wp)
          (user-error "Must be visiting a file")
        (let ((default-directory wp))
          (if other
              (find-file-other-window filename)
            (find-file filename)))))))

(defun altodo--setup-wiki-link-support ()
  "Install buffer-scoped wiki-link advice for `altodo-mode'."
  (unless (advice-member-p #'altodo--convert-wiki-link-to-filename
                           'markdown-convert-wiki-link-to-filename)
    (advice-add 'markdown-convert-wiki-link-to-filename :around
                #'altodo--convert-wiki-link-to-filename))
  (unless (advice-member-p #'altodo--follow-wiki-link
                           'markdown-follow-wiki-link)
    (advice-add 'markdown-follow-wiki-link :around
                #'altodo--follow-wiki-link)))

;;; Mode Definition

;;;###autoload
(define-derived-mode altodo-mode markdown-mode "altodo"
  "Major mode for editing altodo files.

altodo-mode is derived from markdown-mode and provides additional
functionality for managing TODO items with task states, flags,
tags, and dates.

\\{altodo-mode-map}"
  :group 'altodo

  ;; === Disable the GFM checkboxes of markdown-mode completely ===

  ;; 1. Disable the variables (prevents later work)
  (setq-local markdown-make-gfm-checkboxes-buttons nil)

  ;; 2. Remove the hooks (prevents dynamic updates)
  (remove-hook 'after-change-functions
               #'markdown-gfm-checkbox-after-change-function t)

  ;; 3. Delete the existing overlays (the buttons already made)
  (remove-overlays (point-min) (point-max)
                   'type 'markdown-gfm-checkbox-button)

  ;; === Other settings of markdown-mode ===
  (setq-local markdown-hide-markup nil)
  (altodo--setup-wiki-link-support)
  (when (and (bound-and-true-p markdown-enable-wiki-links)
             (bound-and-true-p markdown-wiki-link-fontify-missing)
             (fboundp 'markdown-fontify-buffer-wiki-links))
    (markdown-fontify-buffer-wiki-links))

  ;; === Settings of altodo-mode ===
  ;; Add altodo font-lock keywords after markdown keywords
  ;; This allows markdown inline elements (bold, italic, etc.) to be applied first,
  ;; then altodo faces are added as base colors
  (font-lock-add-keywords nil (altodo-font-lock-keywords) 'append)
  (setq-local indent-line-function #'altodo-indent-line)
  ;; The nesting is written with spaces (see the format specification).
  (setq-local indent-tabs-mode nil)

  ;; Enable font-lock-multiline (already set by markdown-mode, but ensure it)
  (setq-local font-lock-multiline t)

  ;; Disable markdown-mode's indented code block highlighting
  ;; markdown-mode treats 4-space indented lines as code blocks (markdown-pre-face)
  ;; which conflicts with altodo's indented task/comment lines
  (font-lock-remove-keywords nil '((markdown-match-pre-blocks (0 'markdown-pre-face))))

  ;; Restore markdown faces in code blocks after altodo fontification
  (let ((orig-fn font-lock-fontify-region-function))
    (setq-local font-lock-fontify-region-function
                (lambda (beg end &optional loudly)
                  (let* ((result (altodo--call-with-inline-code-cache
                                  (lambda () (funcall orig-fn beg end loudly))))
                         ;; The region that was fontified, which may be more
                         ;; than BEG to END.  `jit-lock' needs it too.
                         (bounds (if (eq (car-safe result) 'jit-lock-bounds)
                                     (cdr result)
                                   (cons beg end))))
                    (altodo--restore-code-block-faces (car bounds) (cdr bounds))
                    result))))

  ;; Restart font-lock-mode to ensure keywords are applied immediately
  ;; This is the standard pattern for derived modes that add font-lock keywords
  (when (and (boundp 'font-lock-mode) font-lock-mode)
    (font-lock-mode -1)
    (font-lock-mode 1)
    ;; Force refontification
    (font-lock-ensure))

  ;; Set up outline mode for folding (extends markdown-mode's outline)

  ;; Add auto-move status to mode line
  (when altodo-show-auto-move-in-mode-line
    (setq-local mode-line-misc-info
                (append mode-line-misc-info
                        '((:eval (when altodo--auto-move-timer " [auto-move]"))))))
  ;; Support both markdown headers and altodo tasks/comments/multiline-comments
  (setq-local outline-regexp
              (concat "\\(?:" markdown-regex-header "\\)"
                      "\\|"
                      "\\(?:^[ ]*\\[.\\]\\)"      ; Task lines
                      "\\|"
                      "\\(?:^[ ]*///\\)"          ; Comment lines
                      "\\|"
                      "\\(?:^[ \t]+[^ \t\n]\\)")) ; Multiline comment first line
  (setq-local outline-level #'altodo--outline-level)
  (setq-local outline-heading-end-regexp "\n")
  (outline-minor-mode 1)
  (setq-local minor-mode-alist
              (delete '(outline-minor-mode " Outl") minor-mode-alist))

  ;; Force font-lock refresh after all configurations
  (when font-lock-mode
    (font-lock-mode -1)
    (font-lock-mode 1))

  ;; Initialize filter system
  (altodo--filter-init)

  ;; Clean up sidebar buffer when source buffer is killed
  (add-hook 'kill-buffer-hook #'altodo-sidebar--on-source-buffer-kill nil t)

  ;; Update the sidebar when the file is saved
  (add-hook 'after-save-hook #'altodo--sidebar-refresh-after-save nil t))

;;; Interactive Commands

;;; Helper function for keymap fallback

(defun altodo--sidebar-refresh-after-save ()
  "Redraw the sidebar of the current buffer after a save, if it is shown.
A hidden sidebar is drawn when it is shown again, so drawing it now would
only make each save slower."
  (let ((sidebar (altodo--get-sidebar-buffer)))
    (when (and sidebar (get-buffer-window sidebar t))
      (altodo-sidebar-refresh))))

(defun altodo--call-parent-command (key)
  "Call parent mode command for KEY.
If parent binding is a keymap (prefix key), read next key and execute.
If no parent binding exists, do nothing."
  (let* ((parent-map (keymap-parent (current-local-map)))
         (parent-binding (when parent-map (lookup-key parent-map key))))
    (cond
     ;; Parent binding is a command
     ((commandp parent-binding)
      (call-interactively parent-binding))
     ;; Parent binding is a keymap (prefix key)
     ((keymapp parent-binding)
      (let* ((next-key (read-key-sequence
                        (format "%s " (key-description key))))
             (full-key (vconcat key next-key))
             (cmd (lookup-key parent-map full-key)))
        (when (commandp cmd)
          (call-interactively cmd))))
     ;; No parent binding - do nothing
     (t nil))))
(defun altodo-toggle-task-state ()
  "Toggle task state between open and done."
  (interactive)
  (save-excursion
    (beginning-of-line)
    (if (looking-at altodo-task-regex)
        (let ((state (match-string 2)))
          (cond
           ((or (string= state altodo-state-open) (string= state " "))
            (altodo-set-task-done))
           ((string= state altodo-state-done)
            (altodo-set-task-open))
           (t
            (altodo-set-task-done))))
      (message "Not on a task line"))))

(defun altodo--change-task-state (state done-tag)
  "Set the task at point to STATE.
DONE-TAG is `add' to add a #done tag, `remove' to remove it, or nil.
A line in a fenced code block is not a task."
  (save-excursion
    (beginning-of-line)
    (if (altodo--task-p)
        (progn
          (altodo--set-task-state state)
          (pcase done-tag
            ('add (altodo--add-done-tag))
            ('remove (altodo--remove-done-tag))))
      (message "Not on a task line"))))

(defun altodo-set-task-open ()
  "Set current task to open state and remove its #done tag."
  (interactive)
  (altodo--change-task-state altodo-state-open 'remove))

(defun altodo-set-task-done ()
  "Set current task to done state and add a #done tag."
  (interactive)
  (altodo--change-task-state altodo-state-done 'add))

(defun altodo-set-task-progress ()
  "Set current task to progress state and remove its #done tag."
  (interactive)
  (altodo--change-task-state altodo-state-progress 'remove))

(defun altodo-set-task-waiting ()
  "Set current task to waiting state and remove its #done tag."
  (interactive)
  (altodo--change-task-state altodo-state-waiting 'remove))

(defun altodo-set-task-cancelled ()
  "Set current task to cancelled state and add a #done tag."
  (interactive)
  (altodo--change-task-state altodo-state-cancelled 'add))

(defun altodo--shift-line-and-comment (delta)
  "Change the indentation of the current line by DELTA columns.
The multi-line comment of a task or `///' line moves with it, so it stays
attached; child tasks do not move."
  (let ((lines (and (or (altodo--task-p) (altodo--comment-p))
                    (altodo--get-multiline-comment-lines))))
    (beginning-of-line)
    (if (> delta 0)
        (insert (make-string delta ?\s))
      (delete-char (- delta)))
    (when lines
      (altodo--indent-multiline-comments lines delta))))

(defun altodo-indent-increase ()
  "Increase indentation of current line or region.
The multi-line comment of the line moves with it; child tasks do not."
  (interactive)
  (if (or (altodo--task-p) (altodo--comment-p) (altodo--multiline-comment-p))
      (if (use-region-p)
          (let ((start (region-beginning))
                (end (region-end)))
            (save-excursion
              (goto-char start)
              (while (< (point) end)
                (beginning-of-line)
                (insert (make-string altodo-indent-size ?\s))
                (forward-line 1)
                (setq end (+ end altodo-indent-size))))
            (altodo--reset-indent-flags))
        (altodo--shift-line-and-comment altodo-indent-size)
        (altodo--reset-indent-flags))
    (message "Not on a task, comment, or multiline comment line")))

(defun altodo-indent-decrease ()
  "Decrease indentation of current line or region.
The multi-line comment of the line moves with it; child tasks do not."
  (interactive)
  (if (or (altodo--task-p) (altodo--comment-p) (altodo--multiline-comment-p))
      (if (use-region-p)
          (let ((start (region-beginning))
                (end (region-end)))
            (save-excursion
              (goto-char start)
              (while (< (point) end)
                (let ((current-indent (altodo--get-current-indent)))
                  (when (>= current-indent altodo-indent-size)
                    (beginning-of-line)
                    (delete-char altodo-indent-size)
                    (setq end (- end altodo-indent-size))))
                (forward-line 1)))
            (altodo--reset-indent-flags))
        (when (>= (altodo--get-current-indent) altodo-indent-size)
          (altodo--shift-line-and-comment (- altodo-indent-size))
          (altodo--reset-indent-flags)))
    (message "Not on a task, comment, or multiline comment line")))

;;; Utility Functions

;; === Outline functions ===

(defun altodo--outline-level ()
  "Return the outline level for the current line.
Supports both markdown headers and altodo tasks/comments/multiline-comments."
  (save-excursion
    (beginning-of-line)
    (cond
     ;; Markdown headers (# ## ### etc.)
     ((looking-at markdown-regex-header)
      (markdown-outline-level))
     ;; Altodo tasks or comments (indentation-based)
     ((looking-at "^\\([ ]*\\)\\(?:\\[.\\]\\|///\\)")
      (1+ (/ (length (match-string 1)) altodo-indent-size)))
     ;; Multiline comment lines (indentation-based, simple check)
     ((and (looking-at "^\\([ \t]+\\)")
           (not (looking-at altodo-task-regex))
           (not (looking-at altodo-comment-regex)))
      (1+ (/ (length (match-string 1)) altodo-indent-size)))
     ;; Default
     (t 1))))

;; === Functions that judge multi-line comments ===

(defvar-local altodo--fence-state-cache nil
  "Cached fence state per line as (KEY . TABLE), or nil.
TABLE maps `line-beginning-position' to \\='top-fence for lines inside a
top-level fenced code block, or to the positive integer comment indent for
lines inside a fenced code block started within a multi-line comment.")

(defvar-local altodo--yaml-front-matter-cache nil
  "Cached end position of leading YAML front matter, as (KEY . POS-OR-NIL).")

(defun altodo--yaml-front-matter-end-pos ()
  "Return buffer position right after leading YAML front matter, or nil.
YAML front matter starts on the first line with `---' and ends on a
subsequent line matching `---' or `...'.  The returned position is the
beginning of the line following the closing delimiter (or `point-max')."
  (let ((key (list (buffer-chars-modified-tick) (point-min) (point-max))))
    (unless (equal (car altodo--yaml-front-matter-cache) key)
      (setq altodo--yaml-front-matter-cache
            (cons key
                  (save-excursion
                    (save-restriction
                      (widen)
                      (goto-char (point-min))
                      (when (looking-at "^---[ \t]*$")
                        (let ((found nil))
                          (while (and (not found)
                                      (zerop (forward-line 1))
                                      (not (eobp)))
                            (when (looking-at "^\\(?:---\\|\\.\\.\\.\\)[ \t]*$")
                              (setq found (line-beginning-position 2))))
                          found)))))))
    (cdr altodo--yaml-front-matter-cache)))

(defun altodo--build-comment-fence-close-index ()
  "Build hash table of closing fence candidates at indent >= `altodo-indent-size'.
Maps (INDENT . CHAR) to ascending list of (LINE-POS . FENCE-LEN)."
  (let ((index (make-hash-table :test 'equal))
        (case-fold-search nil))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (or (altodo--yaml-front-matter-end-pos) (point-min)))
        (while (not (eobp))
          (let ((indent (altodo--leading-spaces)))
            (when (and (>= indent altodo-indent-size)
                       (looking-at "^ +\\(`\\{3,\\}\\|~\\{3,\\}\\)[ \t]*$"))
              (let* ((fence (match-string 1))
                     (key (cons indent (aref fence 0))))
                (push (cons (line-beginning-position) (length fence))
                      (gethash key index)))))
          (forward-line 1))))
    (maphash (lambda (key val) (puthash key (nreverse val) index)) index)
    index))

(defun altodo--has-matching-comment-fence-close-p (index pos indent ch flen)
  "Return non-nil if INDEX has a closing fence after POS for INDENT, CH, FLEN."
  (let ((candidates (gethash (cons indent ch) index))
        (found nil))
    (while (and candidates (not found))
      (let ((entry (car candidates)))
        (when (and (> (car entry) pos) (>= (cdr entry) flen))
          (setq found t)))
      (setq candidates (cdr candidates)))
    found))

(defun altodo--compute-fence-state-table ()
  "Scan the buffer once and return a hash table of fenced code block lines.
Maps `line-beginning-position' to \\='top-fence, \\='yaml-front-matter, or a
positive integer indicating the multi-line comment indentation that owns the
fenced block.  An unclosed fence inside a multi-line comment stays plain
comment text rather than swallowing subsequent headings or tasks."
  (let ((table (make-hash-table :test 'eql))
        (in-fence nil)     ; nil or (KIND CHAR LEN OWNER-INDENT)
        (comment-indent nil)
        (prev-owner-indent nil)
        (close-index nil)
        (fm-end (altodo--yaml-front-matter-end-pos)))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (when fm-end
          (while (and (not (eobp)) (< (point) fm-end))
            (puthash (point) 'yaml-front-matter table)
            (forward-line 1)))
        (let ((case-fold-search nil))
          (while (not (eobp))
            (let ((line-pos (point)))
              (cond
               ;; Inside an open fenced code block.
               (in-fence
                (let* ((kind (nth 0 in-fence))
                       (ch (nth 1 in-fence))
                       (flen (nth 2 in-fence))
                       (owner (nth 3 in-fence))
                       (close-re
                        (if (eq kind 'top)
                            (format "^ \\{0,3\\}%c\\{%d,\\}[ \t]*$" ch flen)
                          (format "^ \\{%d\\}%c\\{%d,\\}[ \t]*$" owner ch flen))))
                  (puthash line-pos (if (eq kind 'top) 'top-fence owner) table)
                  (when (looking-at close-re)
                    (setq in-fence nil)
                    (when (eq kind 'comment)
                      (setq comment-indent owner
                            prev-owner-indent nil)))))
               ;; Top-level fenced code block opener (0-3 spaces).
               ((looking-at "^ \\{0,3\\}\\(`\\{3,\\}\\|~\\{3,\\}\\)")
                (let* ((fence (match-string 1))
                       (ch (aref fence 0))
                       (flen (length fence)))
                  (if (and (= ch ?`)
                           (string-search "`" (buffer-substring-no-properties
                                               (match-end 1) (line-end-position))))
                      ;; Backtick info string cannot contain backticks.
                      (setq comment-indent nil prev-owner-indent nil)
                    (puthash line-pos 'top-fence table)
                    (setq in-fence (list 'top ch flen nil)
                          comment-indent nil
                          prev-owner-indent nil))))
               ;; Task or single-line comment outside fences.
               ((or (looking-at altodo-task-regex)
                    (looking-at altodo-comment-regex))
                (setq prev-owner-indent (altodo--leading-spaces)
                      comment-indent nil))
               ;; Completely empty line ends multi-line comment.
               ((looking-at "^$")
                (setq comment-indent nil
                      prev-owner-indent nil))
               ;; Possible multi-line comment line (and comment-level fence).
               (t
                (let* ((indent (altodo--leading-spaces))
                       (expected (or comment-indent
                                     (and prev-owner-indent
                                          (+ prev-owner-indent
                                             altodo-indent-size)))))
                  (if (and expected (> indent 0) (= indent expected))
                      (progn
                        (setq comment-indent indent
                              prev-owner-indent nil)
                        (when (looking-at
                               (format "^ \\{%d\\}\\(`\\{3,\\}\\|~\\{3,\\}\\)"
                                       indent))
                          (let* ((fence (match-string 1))
                                 (ch (aref fence 0))
                                 (flen (length fence)))
                            (unless (and (= ch ?`)
                                         (string-search
                                          "`"
                                          (buffer-substring-no-properties
                                           (match-end 1) (line-end-position))))
                              (unless close-index
                                (setq close-index
                                      (altodo--build-comment-fence-close-index)))
                              (when (altodo--has-matching-comment-fence-close-p
                                     close-index line-pos indent ch flen)
                                (puthash line-pos indent table)
                                (setq in-fence (list 'comment ch flen indent)))))))
                    (setq comment-indent nil
                          prev-owner-indent nil))))))
            (forward-line 1)))))
    table))

(defun altodo--line-fence-state ()
  "Return the fenced code block state of the current line, or nil.
Returns \\='top-fence for a top-level fenced code block, a positive integer
for a fenced code block inside a multi-line comment (its indent), or nil."
  (when (altodo--fence-marker-in-buffer-p)
    (let ((key (list (buffer-chars-modified-tick) (point-min) (point-max))))
      (unless (equal (car altodo--fence-state-cache) key)
        (setq altodo--fence-state-cache
              (cons key (altodo--compute-fence-state-table))))
      (gethash (line-beginning-position) (cdr altodo--fence-state-cache)))))

(defun altodo--in-fenced-code-block-p ()
  "Return non-nil if point is in a fenced code block (``` or ~~~).
Includes fenced code blocks started inside a multi-line comment.
Indented code blocks of Markdown are not counted: altodo uses indentation
for nesting and multi-line comments, so an indented line is never a code
block, even right after a blank line."
  (and (altodo--fence-marker-in-buffer-p)
       (or (and (altodo--line-fence-state) t)
           (save-match-data
             (and (markdown-get-enclosing-fenced-block-construct) t)))))

(defvar-local altodo--fence-marker-cache nil
  "Whether the buffer may have a fenced block, as (KEY . BOOLEAN), or nil.
KEY is as for `altodo--id-index'.")

(defun altodo--fence-marker-in-buffer-p ()
  "Return non-nil if the buffer may have a fenced block of `markdown-mode'.
Such a block is fenced with ``` or ~~~, or is YAML metadata between lines of
--- (or ..., with `markdown-use-pandoc-style-yaml-metadata').  Without
that text no line is in one, and the search of `markdown-mode', which makes
the fontification slower, is not needed."
  (let ((key (list (buffer-chars-modified-tick) (point-min) (point-max)
                   markdown-use-pandoc-style-yaml-metadata)))
    (unless (equal (car altodo--fence-marker-cache) key)
      (setq altodo--fence-marker-cache
            (cons key
                  (save-excursion
                    (goto-char (point-min))
                    (and (re-search-forward
                          (if markdown-use-pandoc-style-yaml-metadata
                              "```\\|~~~\\|---\\|\\.\\.\\."
                            "```\\|~~~\\|---")
                          nil t)
                         t)))))
    (cdr altodo--fence-marker-cache)))

(defun altodo--leading-spaces ()
  "Return the number of leading spaces of the current line."
  (save-excursion
    (beginning-of-line)
    (skip-chars-forward " ")
    (- (point) (line-beginning-position))))

(defun altodo--task-or-comment-line-p ()
  "Return non-nil if the current line is a task or a `///' comment line.
A line inside a fenced code block is not."
  (save-excursion
    (beginning-of-line)
    (let ((case-fold-search nil))
      (and (or (looking-at altodo-task-regex)
               (looking-at altodo-comment-regex))
           (not (altodo--in-fenced-code-block-p))))))

(defun altodo--multiline-comment-indent-ok-p (indent)
  "Return non-nil if the lines above make an INDENT-space line a comment.
Going up through the lines with the same indentation (including fenced code
blocks owned by that comment indent), the first task or `///' line found
must be indented by `altodo-indent-size' spaces less than INDENT.  A
completely empty line outside a comment fence, or a line with another
indentation, ends the search."
  (save-excursion
    (let ((result nil)
          (done nil))
      (while (not done)
        (if (bobp)
            (setq done t)
          (forward-line -1)
          (let ((fstate (altodo--line-fence-state)))
            (cond
             ((and (integerp fstate) (= fstate indent))
              ;; Inside a fenced block belonging to this multi-line comment.
              nil)
             ((altodo--task-or-comment-line-p)
              (setq result (= indent (+ (altodo--leading-spaces)
                                        altodo-indent-size))
                    done t))
             ((looking-at "^$") (setq done t))
             ((= (altodo--leading-spaces) indent))
             (t (setq done t))))))
      result)))

(defun altodo--multiline-comment-matcher-new (limit)
  "Match multiline comments up to LIMIT.
Each match is one line, without its newline."
  (catch 'found
    (while (and (< (point) limit) (not (eobp)))
      (if (and (or (looking-at " +")
                   (integerp (altodo--line-fence-state)))
               (altodo--multiline-comment-p))
          (let ((line-start (point))
                (line-end (line-end-position)))
            (set-match-data (list line-start line-end))
            (goto-char (1+ line-end))
            (throw 'found t))
        (forward-line 1)))
    nil))

;; === Helper functions ===

(defun altodo--multiline-comment-p ()
  "Check if the current line is a multi-line comment.
A multi-line comment line is indented by exactly `altodo-indent-size'
spaces more than the task or `///' line above it, or has the same
indentation as the multi-line comment line above it.  A line that
contains only that many spaces is included.  Every line other than a task
or `///' line qualifies, including Markdown lists, links and fenced code
blocks.  Lines inside a fenced code block started at the comment indent
continue the comment until the matching closing fence.  Outside a fenced
code block, a completely empty line or a line with another indentation
ends the comment."
  (save-excursion
    (beginning-of-line)
    (let ((fstate (altodo--line-fence-state)))
      (cond
       ((integerp fstate) t)
       ((memq fstate '(top-fence yaml-front-matter)) nil)
       (t
        (let ((indent (altodo--leading-spaces)))
          (and (> indent 0)
               (not (altodo--task-p))
               (not (altodo--comment-p))
               (altodo--multiline-comment-indent-ok-p indent))))))))

(defun altodo--multiline-comment-list-matcher (limit)
  "Match list items in multiline comments up to LIMIT.
Only matches when `altodo-enable-markdown-in-multiline-comments' is non-nil."
  (when altodo-enable-markdown-in-multiline-comments
    (catch 'found
      (while (and (< (point) limit) (not (eobp)))
        (if (re-search-forward "^[ \t]+\\([-*+]\\|[0-9]+\\.\\)[ \t]+\\(.*\\)$" limit t)
            (save-excursion
              (beginning-of-line)
              (if (and (not (looking-at altodo-task-regex))
                       (not (looking-at altodo-comment-regex))
                       (altodo--multiline-comment-p))  ; only in a multi-line comment
                  (throw 'found t)
                (goto-char (match-end 0))))
          (goto-char limit)))
      nil)))

(defun altodo--set-task-state (state)
  "Set task state at current point to STATE."
  (save-excursion
    (beginning-of-line)
    (when (looking-at altodo-task-regex)
      (replace-match state nil nil nil 2)
      (when altodo-auto-save
        (save-buffer)))))

(defconst altodo--done-tag-value-regex
  "\\(?:\"[^\"]*\"\\|[^[:space:]]+\\)"
  "Regexp for the value of the #done tag: a word or a double-quoted string.")

(defun altodo--done-tag-timestamp ()
  "Return the timestamp for a new #done tag.
Without `altodo-done-tag-datetime-format', it is ISO 8601 with the time zone
offset.  With a format, it is the result of the format alone.  A result that
has a space is double-quoted, as the tag syntax requires."
  (let* ((now (current-time))
         (zone (if altodo-use-local-timezone nil t))
         (timestamp
          (if altodo-done-tag-datetime-format
              (format-time-string altodo-done-tag-datetime-format now zone)
            (format-time-string "%Y-%m-%dT%H:%M:%S%:z" now zone))))
    (if (string-match-p "[[:space:]]" timestamp)
        (concat "\"" (replace-regexp-in-string "\"" "" timestamp) "\"")
      timestamp)))

(defun altodo--add-done-tag ()
  "Add a #done tag with the current time at the end of the current line.
Nothing is added when the line already ends with a #done tag."
  (save-excursion
    (end-of-line)
    (unless (looking-back (concat "#done:" altodo--done-tag-value-regex)
                          (line-beginning-position))
      (insert " #done:" (altodo--done-tag-timestamp)))))

(defun altodo--remove-done-tag ()
  "Remove #done tag from current line."
  (save-excursion
    (beginning-of-line)
    (when (re-search-forward (concat " #done:\\(?:" altodo--done-tag-value-regex "\\)?")
                             (line-end-position) t)
      (replace-match ""))))

(defun altodo--find-previous-task-line ()
  "Find the previous task or comment line, skipping multiline comments."
  (save-excursion
    (forward-line -1)
    ;; Skip empty lines and indented lines (multiline comments)
    (while (and (not (bobp))
                (or (looking-at "^$")
                    (and (looking-at "^[ \t]+")
                         (not (looking-at altodo-task-regex))
                         (not (looking-at altodo-comment-regex)))))
      (forward-line -1))
    (when (or (altodo--task-p) (altodo--comment-p))
      (point))))

(defun altodo--task-p ()
  "Check if current line is a task line.
Returns nil if in a code block.
Returns t if current line is a task line, nil otherwise."
  (save-excursion
    (beginning-of-line)
    (let ((case-fold-search nil))
      (and (not (altodo--in-fenced-code-block-p))
           (looking-at altodo-task-regex)
           t))))

(defun altodo--comment-p ()
  "Check if current line is a single-line comment.
Returns nil if in a code block.
Returns t if current line is a single-line comment, nil otherwise."
  (save-excursion
    (beginning-of-line)
    (and (not (altodo--in-fenced-code-block-p))
         (looking-at altodo-comment-regex)
         t)))

(defun altodo--empty-task-line-p ()
  "Check if current line is an empty task line ([ ] only).
Returns the indentation string if true, nil otherwise."
  (save-excursion
    (beginning-of-line)
    (when (looking-at "^\\([ ]*\\)\\[.\\][ ]*$")
      (match-string 1))))

(defun altodo--get-current-indent ()
  "Get current line indentation level."
  (save-excursion
    (beginning-of-line)
    (looking-at "^[ ]*")
    (length (match-string 0))))

(defun altodo--get-line-indent (pos)
  "Get indentation level of line at position POS."
  (save-excursion
    (goto-char pos)
    (altodo--get-current-indent)))

(defun altodo--normalize-indent (indent)
  "Normalize INDENT to next multiple of `altodo-indent-size`."
  (let ((remainder (mod indent altodo-indent-size)))
    (if (zerop remainder)
        indent
      (+ indent (- altodo-indent-size remainder)))))

(defun altodo--previous-line-empty-p ()
  "Check if previous line is empty (not task/comment/multiline-comment)."
  (save-excursion
    (forward-line -1)
    (not (or (altodo--task-p) (altodo--comment-p) (altodo--multiline-comment-p)))))

(defun altodo--get-previous-task-indent ()
  "Get indent of previous task line, or 0 if none."
  (let ((prev-task-pos (altodo--find-previous-task-line)))
    (if prev-task-pos
        (altodo--get-line-indent prev-task-pos)
      0)))

(defun altodo--set-line-indent (indent)
  "Set current line indentation to INDENT spaces."
  (save-excursion
    (beginning-of-line)
    (delete-horizontal-space)
    (indent-to indent)))

(defvar-local altodo--last-indent-action nil
  "Track last indent action: \\='adjust, \\='increase, \\='same, \\='decrease.")

(defvar-local altodo--last-indent-line nil
  "Track line number of last indent action.")

(defvar-local altodo--original-indent nil
  "Track original indent level before first action.")

;;; Filter Variables

(defvar-local altodo--filter-overlays nil
  "List of overlays used for filtering.")

(defvar-local altodo--filter-mode nil
  "Current filter mode symbol (e.g., \\='done, \\='progress, \\='tag).")


;;; Filter Helper Functions

(defun altodo--filter-find-overlay (line-start line-end)
  "Find existing filter overlay for the line from LINE-START to LINE-END.
Returns the overlay if found, nil otherwise."
  ;; `overlays-in' uses the overlay tree, so this does not scan every
  ;; overlay of the buffer.
  (seq-find (lambda (ov)
              (and (eq (overlay-get ov 'category) 'altodo-filter)
                   (= (overlay-start ov) line-start)
                   (= (overlay-end ov) line-end)))
            (overlays-in line-start line-end)))

(defun altodo--filter-create-overlay (line-start line-end invisible)
  "Create a new filter overlay from LINE-START to LINE-END.
If INVISIBLE is non-nil, the overlay is initially invisible.
Returns the created overlay."
  (let ((ov (make-overlay line-start line-end)))
    (overlay-put ov 'category 'altodo-filter)
    (overlay-put ov 'invisible invisible)
    (overlay-put ov 'evaporate t)
    (push ov altodo--filter-overlays)
    ov))

(defvar altodo--filter-defer-prune nil
  "Non-nil while the caller prunes `altodo--filter-overlays' afterward.")

(defun altodo--filter-remove-overlay (line-start line-end)
  "Remove overlay for line from LINE-START to LINE-END.
Returns t if overlay was removed, nil otherwise.
While `altodo--filter-defer-prune' is non-nil, the deleted overlay stays in
`altodo--filter-overlays'; the caller removes the deleted overlays at once
with `altodo--filter-prune-overlays' (a `delq' per line would scan the list
for every line)."
  (let ((ov (altodo--filter-find-overlay line-start line-end)))
    (when ov
      (delete-overlay ov)
      (unless altodo--filter-defer-prune
        (setq altodo--filter-overlays (delq ov altodo--filter-overlays)))
      t)))

(defun altodo--filter-prune-overlays ()
  "Remove the deleted overlays from `altodo--filter-overlays'."
  (setq altodo--filter-overlays
        (seq-filter #'overlay-buffer altodo--filter-overlays)))

(defun altodo--filter-show-multiline-comments (range-start range-end)
  "Show multiline comments in range from RANGE-START to RANGE-END.
Removes overlays for all lines in the range to make them visible."
  (save-excursion
    (goto-char range-start)
    (while (< (point) range-end)
      (altodo--filter-remove-overlay (line-beginning-position)
                                     (1+ (line-end-position)))
      (forward-line 1))))


;;; Filter Heading Cache

(defvar-local altodo--heading-cache nil
  "Cache of heading ranges: ((heading-text . (start . end)) ...).
It is valid while `altodo--heading-cache-tick' is the modification tick of
the buffer.")

(defvar-local altodo--heading-cache-tick nil
  "Value of `buffer-chars-modified-tick' when the heading cache was made.")

(defvar-local altodo--heading-range-table nil
  "Hash table from a regexp to the ranges of the headings that match it.")

(defun altodo--heading-ranges-matching (regexp)
  "Return the ranges (START . END) of the headings that match REGEXP.
REGEXP is searched in the text of each heading, so every heading with a
match counts, and the range of a heading includes its child headings.  The
ranges come from the heading cache, which is made again after the buffer
changes."
  (unless (eql altodo--heading-cache-tick (buffer-chars-modified-tick))
    (altodo--compute-all-heading-ranges))
  (let ((ranges (gethash regexp altodo--heading-range-table 'miss)))
    (when (eq ranges 'miss)
      (setq ranges (cl-loop for entry in altodo--heading-cache
                            when (string-match-p regexp (car entry))
                            collect (cdr entry)))
      (puthash regexp ranges altodo--heading-range-table))
    ranges))


;;; Modeline Helper Functions

(defvar altodo--mode-line-keymap nil
  "Cached keymap for mode-line AND/OR toggle.")

(defun altodo--get-mode-line-keymap ()
  "Get or create cached keymap for mode-line AND/OR toggle."
  (unless altodo--mode-line-keymap
    (let ((map (make-sparse-keymap)))
      (define-key map [mode-line mouse-1] 'altodo-sidebar--toggle-filter-mode)
      (setq altodo--mode-line-keymap map)))
  altodo--mode-line-keymap)

(defun altodo-sidebar--toggle-filter-mode (_event)
  "Toggle between AND and OR filter modes.
EVENT is the mouse event.  A multiple selection is kept and filtered again
with the new mode, as with \\[altodo-sidebar-toggle-combine-mode]."
  (interactive "e")
  (altodo--with-sidebar-buffer
   (lambda ()
     (setq altodo-sidebar--combine-mode
           (if (eq altodo-sidebar--combine-mode 'and) 'or 'and))
     (when (altodo-sidebar--multiple-p)
       (altodo-sidebar--apply-combined-filter)
       (altodo-sidebar-refresh))
     (altodo--update-sidebar-modeline))))

(defun altodo--get-sidebar-modeline-string ()
  "Get modeline string for sidebar with clickable AND/OR toggle.
Returns string like \\='[AND] (Single)\\=' or \\='[OR] (Multiple)\\='."
  (when (and (boundp 'altodo-sidebar--combine-mode)
             (boundp 'altodo-sidebar--selection-mode))
    (let ((mode-str (if (eq altodo-sidebar--combine-mode 'or) "[OR]" "[AND]"))
          (selection-str (if (eq altodo-sidebar--selection-mode 'multiple)
                             "(Multiple)"
                           "(Single)")))
      (concat (propertize mode-str
                          'local-map (altodo--get-mode-line-keymap)
                          'help-echo "Click to toggle AND/OR mode"
                          'mouse-face 'mode-line-highlight)
              " "
              selection-str))))

(defun altodo--update-sidebar-modeline ()
  "Update the mode line of the sidebar of the current buffer.
The state shown is that of the sidebar buffer, whichever buffer is current,
so two sidebars do not show each other's state."
  (when altodo-sidebar-modeline-enabled
    (altodo--with-sidebar-buffer
     (lambda ()
       (setq altodo-sidebar-modeline-string
             (or (altodo--get-sidebar-modeline-string) ""))))
    (force-mode-line-update t)))

;;; Multiple sidebar buffer support

(defun altodo-sidebar--get-buffer (&optional source-buffer)
  "Return sidebar buffer for SOURCE-BUFFER from alist.
If SOURCE-BUFFER is nil, use current buffer."
  (let ((buf (cdr (assoc (or source-buffer (current-buffer)) altodo-sidebar--buffer-alist))))
    (when (and buf (buffer-live-p buf)) buf)))

(defun altodo-sidebar--get-or-create-buffer (source-buffer)
  "Get or create sidebar buffer for SOURCE-BUFFER."
  (or (altodo-sidebar--get-buffer source-buffer)
      (let ((buf (generate-new-buffer
                  (format "*altodo-sidebar<%s>*" (buffer-name source-buffer)))))
        (with-current-buffer buf
          (setq-local altodo-sidebar--source-buffer source-buffer))
        (push (cons source-buffer buf) altodo-sidebar--buffer-alist)
        buf)))

(defun altodo-sidebar--cleanup-buffer (source-buffer)
  "Clean up sidebar buffer for SOURCE-BUFFER."
  (when-let ((buf (altodo-sidebar--get-buffer source-buffer)))
    (kill-buffer buf))
  (setq altodo-sidebar--buffer-alist
        (assoc-delete-all source-buffer altodo-sidebar--buffer-alist)))

(defun altodo-sidebar--on-source-buffer-kill ()
  "Clean up sidebar buffer when source buffer is killed."
  (altodo-sidebar--cleanup-buffer (current-buffer)))

(defun altodo--get-sidebar-buffer (&optional source-buffer)
  "Get sidebar buffer if it exists and is live.
Returns buffer or nil.
Can be called from either source or sidebar buffer.
SOURCE-BUFFER defaults to the current buffer."
  (let ((src (or source-buffer (current-buffer))))
    ;; If called from sidebar buffer, return current buffer
    (if (buffer-local-value 'altodo-sidebar--source-buffer src)
        (when (buffer-live-p src) src)
      (altodo-sidebar--get-buffer src))))

(defun altodo--with-sidebar-buffer (body-fn)
  "Execute BODY-FN in sidebar buffer context if it exists.
Returns result of BODY-FN or nil if sidebar buffer doesn\\='t exist."
  (let ((sidebar-buf (altodo--get-sidebar-buffer)))
    (when sidebar-buf
      (with-current-buffer sidebar-buf
        (funcall body-fn)))))


;;; Filter Main Functions

(defun altodo--compile-filter-predicate (entry)
  "Compile filter ENTRY to predicate function.
Returns a predicate function that can be used with altodo--filter-lines."
  (let ((pattern (plist-get entry :pattern))
        (type (plist-get entry :type)))
    (cond
     ((eq type 'search-lambda)
      (if (altodo--entry-code-permitted-p entry)
          pattern
        (lambda () nil)))
     ((eq type 'search-simple)
      (altodo--compile-simple-pattern pattern))
     (t (lambda () nil)))))

(defun altodo--combine-predicates (predicates combine-mode)
  "Combine multiple PREDICATES with COMBINE-MODE.
COMBINE-MODE is \\='and or \\='or.
Returns a new predicate function that combines all predicates."
  (cond
   ((eq combine-mode 'and)
    (lambda ()
      (catch 'found
        (dolist (pred predicates)
          (unless (funcall pred)
            (throw 'found nil)))
        t)))
   ((eq combine-mode 'or)
    (lambda ()
      (catch 'found
        (dolist (pred predicates)
          (when (funcall pred)
            (throw 'found t)))
        nil)))
   (t
    (error "Invalid combine-mode: %s" combine-mode))))

(defmacro altodo--with-filter-rollback (&rest body)
  "Run BODY; if it signals an error, remove the filter overlays and re-signal.
A predicate that fails halfway would otherwise leave only some of the lines
hidden, which looks like a filter result."
  (declare (indent 0))
  `(condition-case err
       (progn ,@body)
     (error
      (mapc #'delete-overlay altodo--filter-overlays)
      (setq altodo--filter-overlays nil)
      (message "altodo: filter failed, the filter was cleared: %s"
               (error-message-string err))
      (signal (car err) (cdr err)))))

(cl-defun altodo--filter-lines (predicate &optional (show-multiline-comment 'auto)
                                          display-context)
  "Apply filter using PREDICATE function.
PREDICATE is called at the beginning of each line.
If PREDICATE returns t, the line is shown; otherwise, it is hidden.
SHOW-MULTILINE-COMMENT controls whether to show multiline comments attached
to matching task/comment lines: t shows them, nil hides them, and `auto',
the default, shows them only when DISPLAY-CONTEXT is `all'.
DISPLAY-CONTEXT (default \\='heading-only) controls display of heading and
comment lines:
  - \\='all: show heading and multiline comments
  - \\='heading-only: show heading only
  - \\='parents: show heading and ancestor tasks of matched lines
  - \\='none: show matched lines only"
  (let* ((ctx (or display-context 'heading-only))
         (show-multiline (if (eq show-multiline-comment 'auto)
                             (eq ctx 'all)
                           show-multiline-comment))
         (matched-line-numbers nil)
         (current-line-number 1))

    ;; Fill the heading cache
    (altodo--compute-all-heading-ranges)

    (unwind-protect
        (let ((altodo--filter-defer-prune t))
          (altodo--with-filter-rollback
           (save-excursion
             ;; First pass: create overlays for all lines
             (goto-char (point-min))
             (while (not (eobp))
               (let* ((line-start (line-beginning-position))
                      (line-end (1+ (line-end-position))))
                 (unless (altodo--filter-find-overlay line-start line-end)
                   (altodo--filter-create-overlay line-start line-end t)))
               (forward-line 1))

             ;; Second pass: remove overlays for matched lines and collect line numbers
             (setq current-line-number 1)
             (goto-char (point-min))
             (while (not (eobp))
               (let* ((line-start (line-beginning-position))
                      (line-end (1+ (line-end-position)))
                      (match (funcall predicate)))
                 (if match
                     ;; Show line: remove overlay if exists
                     (progn
                       (altodo--filter-remove-overlay line-start line-end)
                       ;; Collect matched line numbers for display-context processing
                       (push current-line-number matched-line-numbers)

                       ;; Handle multiline comments if show-multiline is t
                       (when show-multiline
                         (let ((comment-range (altodo--get-multiline-comment-range)))
                           (when comment-range
                             (altodo--filter-show-multiline-comments (car comment-range) (cdr comment-range))))))))

               (forward-line 1)
               (setq current-line-number (1+ current-line-number)))

             ;; Third pass: apply display-context option
             (when (and matched-line-numbers (not (eq ctx 'none)))
               (let ((display-lines (sort (altodo--compute-display-lines
                                           (nreverse matched-line-numbers) ctx
                                           show-multiline)
                                          #'<))
                     (current-line 1))
                 ;; Walk the sorted line numbers once instead of counting lines
                 ;; from the beginning of the buffer for each of them.
                 (goto-char (point-min))
                 (dolist (line-num display-lines)
                   (forward-line (- line-num current-line))
                   (setq current-line line-num)
                   (altodo--filter-remove-overlay (line-beginning-position)
                                                  (1+ (line-end-position)))))))))
      (altodo--filter-prune-overlays))

    ;; Force redisplay after all overlays are processed
    (redisplay t)))

;;; Display Context Helper Functions


(defun altodo--collapse-blank-lines (display-lines)
  "Collapse consecutive blank lines to single blank line.
Return new DISPLAY-LINES with consecutive blank lines reduced to one."
  (let ((sorted-lines (sort (copy-sequence display-lines) #'<))
        (result nil)
        (prev-blank-p nil)
        (current-line 1))
    (save-excursion
      (goto-char (point-min))
      (dolist (line sorted-lines)
        ;; Move from the previous line number instead of the buffer start.
        (forward-line (- line current-line))
        (setq current-line line)
        (let ((blank-p (looking-at "^[ \t]*$")))
          (if (and blank-p prev-blank-p)
              ;; Skip consecutive blank lines
              nil
            ;; Add line
            (push line result)
            (setq prev-blank-p blank-p)))))
    (nreverse result)))

(defun altodo--add-heading-spacing (display-lines heading-line
                                                  &optional later-line-p)
  "Add spacing lines before and after HEADING-LINE to DISPLAY-LINES.
Always add the line after the heading.
Add the line before the heading only if DISPLAY-LINES already has a line
after this heading.  A non-nil LATER-LINE-P tells that DISPLAY-LINES has such
a line, which saves scanning the list.  Return the new DISPLAY-LINES."
  ;; Always add line after heading
  (let ((next-line (1+ heading-line)))
    (unless (member next-line display-lines)
      (push next-line display-lines)))
  ;; Add line before heading only if not first heading
  ;; (i.e., if there are lines after this heading already in display-lines)
  (when (or later-line-p
            (seq-some (lambda (line) (> line heading-line)) display-lines))
    (let ((prev-line (1- heading-line)))
      (when (and (> prev-line 0)
                 (not (member prev-line display-lines)))
        (push prev-line display-lines))))
  ;; Always add heading line
  (unless (member heading-line display-lines)
    (push heading-line display-lines))
  display-lines)

(defvar altodo--goto-line-cache nil
  "Cons of a line number and its position, used by `altodo--goto-line'.
Bind this to nil around a loop that visits many lines in ascending order.")

(defun altodo--goto-line (line-num)
  "Move point to the beginning of line LINE-NUM.
Counts lines from the line cached in `altodo--goto-line-cache' when
LINE-NUM is at or after it, and from the beginning of the buffer otherwise."
  (let ((cache altodo--goto-line-cache))
    (if (and cache (>= line-num (car cache)))
        (progn (goto-char (cdr cache))
               (forward-line (- line-num (car cache))))
      (goto-char (point-min))
      (forward-line (1- line-num)))
    (setq altodo--goto-line-cache (cons line-num (point)))))

;; A heading range is (HEADING-LINE START-LINE END-LINE) in line numbers:
;; the lines START-LINE..END-LINE belong to the heading at HEADING-LINE.
;; END-LINE is the line of the heading that ends the range (inclusive).

(defun altodo--heading-line-ranges (heading-ranges)
  "Return HEADING-RANGES as a vector of (HEADING-LINE START-LINE END-LINE).
HEADING-RANGES is the alist from `altodo--compute-all-heading-ranges', whose
ranges are buffer positions.  The vector keeps the buffer order."
  (save-excursion
    (vconcat
     (mapcar (lambda (entry)
               (let* ((range (cdr entry))
                      (start-line (progn (goto-char (car range))
                                         (+ (line-number-at-pos)
                                            (if (bolp) 0 1))))
                      (end-line (progn (goto-char (cdr range))
                                       (line-number-at-pos)))
                      ;; The heading is the line before the range, or two
                      ;; lines before it when that line is an underline.
                      (heading-line
                       (progn (goto-char (car range))
                              (forward-line -1)
                              (if (looking-at "^ \\{0,3\\}#+[ \t]+")
                                  (1- start-line)
                                (- start-line 2)))))
                 (list heading-line start-line end-line)))
             heading-ranges))))

(defun altodo--map-lines-to-headings (lines line-ranges)
  "Map each line number in LINES to the indexes of LINE-RANGES containing it.
LINE-RANGES is the vector from `altodo--heading-line-ranges'.  The result is
a hash table; the indexes of a line are in buffer order (outer heading first).
Heading ranges nest, so one pass over the sorted LINES with a stack of the
ranges that contain the current line is enough."
  (let ((table (make-hash-table))
        (count (length line-ranges))
        (next 0)
        (stack nil))
    (dolist (line (sort (delete-dups (copy-sequence lines)) #'<))
      (while (and (< next count) (<= (nth 1 (aref line-ranges next)) line))
        (while (and stack
                    (< (nth 2 (aref line-ranges (car stack)))
                       (nth 1 (aref line-ranges next))))
          (pop stack))
        (push next stack)
        (setq next (1+ next)))
      (while (and stack (< (nth 2 (aref line-ranges (car stack))) line))
        (pop stack))
      (when stack
        (puthash line (reverse stack) table)))
    table))

(defun altodo--add-comment-lines (line-num max-line display-lines seen)
  "Add the multiline comment lines of line LINE-NUM to DISPLAY-LINES.
MAX-LINE is the number of the last line.  SEEN is the hash table of the
lines in DISPLAY-LINES; it is updated.  Returns the new DISPLAY-LINES.
The range from `altodo--get-multiline-comment-range' ends at the beginning
of the line after the comment, which is not added."
  (save-excursion
    (altodo--goto-line line-num)
    (let ((line-start (point))
          (comment-range (altodo--get-multiline-comment-range)))
      (when comment-range
        (goto-char (car comment-range))
        ;; The range starts at LINE-NUM itself on the last line of a buffer
        ;; without a final newline, as `forward-line' cannot move past it.
        (let ((comment-line (if (= (car comment-range) line-start)
                                (min line-num max-line)
                              (1+ (min line-num max-line))))
              (iter 0))
          (while (and (< (point) (cdr comment-range)) (< iter 1000))
            (unless (gethash comment-line seen)
              (puthash comment-line t seen)
              (push comment-line display-lines))
            (setq iter (1+ iter))
            (if (and (zerop (forward-line 1)) (bolp))
                (setq comment-line (1+ comment-line))
              ;; End of the buffer: the next lines would repeat this one.
              (setq iter 1000)))))))
  display-lines)

(cl-defun altodo--compute-display-lines (matched-lines display-context
                                                    &optional (show-multiline 'auto))
  "Compute display lines based on DISPLAY-CONTEXT option.
MATCHED-LINES: list of line numbers that match the filter
DISPLAY-CONTEXT: \\='all, \\='heading-only, \\='parents, or \\='none
SHOW-MULTILINE: t includes multiline comments of matched lines, nil omits
them, and `auto' (default) includes them only when DISPLAY-CONTEXT is `all'.
Returns: list of line numbers to display (including heading, ancestor, and
comment lines)."
  ;; Fill the heading cache, as the other filter functions use it.
  (let ((heading-ranges (altodo--compute-all-heading-ranges))
        (effective-multiline (if (eq show-multiline 'auto)
                                 (eq display-context 'all)
                               show-multiline)))
    (if (not (memq display-context '(all heading-only parents)))
        matched-lines
      (let* ((display-lines matched-lines)
             ;; The lines of DISPLAY-LINES, for the membership tests.
             (seen (make-hash-table))
             (max-line (save-excursion (goto-char (point-max))
                                       (line-number-at-pos)))
             (line-ranges (altodo--heading-line-ranges heading-ranges))
             (headings-of-line
              (altodo--map-lines-to-headings
               (mapcar (lambda (line) (min line max-line)) matched-lines)
               line-ranges))
             (altodo--goto-line-cache nil))
        (dolist (line matched-lines)
          (puthash line t seen))
        (dolist (line-num matched-lines)
          (let ((line (min line-num max-line)))
            ;; Add the headings that contain the line.
            (dolist (index (gethash line headings-of-line))
              (let ((heading-line (car (aref line-ranges index))))
                (unless (gethash heading-line seen)
                  (let ((previous display-lines))
                    ;; LINE is in the range of the heading, so DISPLAY-LINES
                    ;; has a line after the heading.
                    (setq display-lines (altodo--add-heading-spacing
                                         display-lines heading-line t))
                    (let ((added display-lines))
                      (while (not (eq added previous))
                        (puthash (car added) t seen)
                        (setq added (cdr added))))))))
            ;; When `parents', include all ancestor task lines of the match.
            (when (eq display-context 'parents)
              (save-excursion
                (altodo--goto-line line)
                (let ((parent-pos (car (altodo--line-ancestors))))
                  (while parent-pos
                    (goto-char parent-pos)
                    (let ((parent-line (line-number-at-pos)))
                      (unless (gethash parent-line seen)
                        (puthash parent-line t seen)
                        (push parent-line display-lines)))
                    (setq parent-pos (car (altodo--line-ancestors))))))))
          (when (and (memq display-context '(all parents)) effective-multiline)
            (setq display-lines
                  (altodo--add-comment-lines line-num max-line display-lines
                                             seen))))
        (if (eq display-context 'all)
            display-lines
          (altodo--collapse-blank-lines display-lines))))))

;;; Filter Predicate Functions

(defun altodo--line-state-p (state)
  "Return t if current line has STATE.
STATE should be one of the altodo-state-* constants."
  (let ((case-fold-search nil))
    (and (looking-at (format "^[ ]*\\[%s\\]\\(?: \\|$\\)" (regexp-quote state)))
         ;; The pattern first: the check of the code block is slow.
         (not (altodo--in-fenced-code-block-p)))))

(defun altodo--line-done-p ()
  "Return t if current line is a done task, nil otherwise."
  (altodo--line-state-p altodo-state-done))

(defun altodo--line-progress-p ()
  "Return t if current line is a progress task, nil otherwise."
  (altodo--line-state-p altodo-state-progress))

(defun altodo--line-open-p ()
  "Return t if current line is an open task, nil otherwise."
  (altodo--line-state-p altodo-state-open))

(defun altodo--line-has-tag-p (tag)
  "Return t if the current line has TAG.
TAG is a tag name such as \"important\" (without #), or NAME:VALUE for a tag
with a value.  A tag is what `altodo-tag-with-value-regex' and
`altodo-tag-without-value-regex' match, as in the highlighting and in the
dynamic filters: `#' after a space or at the beginning of the line, and a name
of letters, digits, `_' and `-'.  The case is ignored.  Only task lines and
`///' lines have tags."
  (save-excursion
    (beginning-of-line)
    (and (or (altodo--task-p) (altodo--comment-p))
         (seq-some (lambda (found) (string-equal-ignore-case found tag))
                   (altodo--line-extract-all-tags
                    (if (string-search ":" tag) "all" "name-only")))
         t)))

(defun altodo--string-to-valid-number (str)
  "Convert STR to number if valid, otherwise return nil.
Uses only standard Emacs Lisp functions.
Supports integers, floats, and scientific notation."
  (when (and (stringp str) (not (string-empty-p str)))
    (when (string-match-p "^[+-]?\\([0-9]+\\(\\.[0-9]*\\)?\\|\\.[0-9]+\\)\\([eE][+-]?[0-9]+\\)?$" str)
      (string-to-number str))))

(defun altodo--extract-tag-value (match-string)
  "Extract tag value from MATCH-STRING, removing quotes if present."
  (let ((value match-string))
    (if (and (string-prefix-p "\"" value)
             (string-suffix-p "\"" value))
        (substring value 1 -1)
      value)))

(defun altodo--line-get-tag-value (tag)
  "Get value of TAG on current line.
Returns value string or nil if tag not found.
TAG should be a string like \"priority\" (without #)."
  (save-excursion
    (beginning-of-line)
    (when (or (altodo--task-p) (altodo--comment-p))
      (let* ((raw (buffer-substring-no-properties
                   (line-beginning-position) (line-end-position)))
             (line (altodo--mask-inline-code raw))
             (re (concat "\\(?:^\\|[ \t]\\)#" (regexp-quote tag)
                         ":\\(\"[^\"]*\"\\|[^[:space:]]+\\)"))
             (pos 0)
             (found nil))
        (while (and (not found) (string-match re line pos))
          (let ((end (match-end 1)))
            (if (altodo--string-tag-end-ok-p line end)
                (setq found (altodo--extract-tag-value (match-string 1 line)))
              (setq pos (1+ (match-beginning 0))))))
        found))))

(defun altodo--line-has-tag-value-p (tag value)
  "Return t if current line has TAG with VALUE.
TAG should be a string like \"priority\" (without #).
VALUE should be a string."
  (let ((actual-value (altodo--line-get-tag-value tag)))
    (and actual-value (string= actual-value value))))

(defun altodo--line-has-tag-value-any-p (tag values)
  "Return t if current line has TAG with any of VALUES.
TAG should be a string like \"priority\" (without #).
VALUES should be a list of strings."
  (let ((actual-value (altodo--line-get-tag-value tag)))
    (and actual-value (member actual-value values))))

(defun altodo--line-has-tag-value-numeric-p (tag op value)
  "Return t if current line has TAG with numeric value matching OP VALUE.
TAG should be a string like \"estimate\" (without #).
OP should be a comparison operator: >, <, =, >=, <=.
VALUE should be a number."
  (let* ((actual-value (altodo--line-get-tag-value tag))
         (actual-num (and actual-value (altodo--string-to-valid-number actual-value))))
    (when actual-num
      (cond
       ((eq op '>) (> actual-num value))
       ((eq op '<) (< actual-num value))
       ((eq op '=) (= actual-num value))
       ((eq op '>=) (>= actual-num value))
       ((eq op '<=) (<= actual-num value))
       (t nil)))))

(defun altodo--line-priority-level ()
  "Return priority level (1 to 3) of current task or `///' line, or nil."
  (save-excursion
    (beginning-of-line)
    (let ((case-fold-search nil))
      (when (not (altodo--in-fenced-code-block-p))
        (cond
         ((looking-at altodo-task-regex)
          (nth 1 (altodo--parse-flags (match-string 3))))
         ((looking-at altodo-comment-regex)
          (nth 1 (altodo--parse-flags (match-string 2))))
         (t nil))))))

(defun altodo--parse-priority-condition (spec)
  "Parse priority level SPEC and return a predicate function.
SPEC is \"1\", \"2\", \"3\", or \"OP N\" where OP is one of >, <, =, >=, <=
and N is 1, 2, or 3."
  (let ((trimmed (string-trim spec)))
    (cond
     ((string-match "\\`\\([123]\\)\\'" trimmed)
      (let ((target (string-to-number (match-string 1 trimmed))))
        (lambda ()
          (let ((lvl (altodo--line-priority-level)))
            (and lvl (= lvl target))))))
     ((string-match "\\`\\(>=\\|<=\\|>\\|<\\|=\\)[ \t]*\\([123]\\)\\'" trimmed)
      (let ((op (intern (match-string 1 trimmed)))
            (target (string-to-number (match-string 2 trimmed))))
        (lambda ()
          (let ((lvl (altodo--line-priority-level)))
            (when lvl
              (pcase op
                ('> (> lvl target))
                ('< (< lvl target))
                ('= (= lvl target))
                ('>= (>= lvl target))
                ('<= (<= lvl target))))))))
     (t (error "Invalid priority condition: %s (expected 1-3 or OP 1-3)" spec)))))

(defun altodo--line-has-priority-p ()
  "Return t if current task or `///' line has priority flag (!), nil otherwise.
Priority flag can be one or more \\='!\\=' characters followed by a space.
It may follow a star flag."
  (and (altodo--line-priority-level) t))

(defun altodo--line-has-star-p ()
  "Return t if current task or `///' line has star flag (+), nil otherwise.
It may follow a priority flag."
  (save-excursion
    (beginning-of-line)
    (let ((case-fold-search nil))
      (when (not (altodo--in-fenced-code-block-p))
        (cond
         ((looking-at altodo-task-regex)
          (altodo--has-star-flag-p (match-string 3)))
         ((looking-at altodo-comment-regex)
          (altodo--has-star-flag-p (match-string 2)))
         (t nil))))))

(defun altodo--line-has-any-tag-p (tags)
  "Return t if current line has any of the TAGS, nil otherwise.
TAGS should be a list of tag strings (without @)."
  (catch 'found
    (dolist (tag tags)
      (when (altodo--line-has-tag-p tag)
        (throw 'found t)))
    nil))

(defun altodo--line-has-all-tags-p (tags)
  "Return t if current line has all of the TAGS, nil otherwise.
TAGS should be a list of tag strings (without @)."
  (catch 'found
    (dolist (tag tags)
      (unless (altodo--line-has-tag-p tag)
        (throw 'found nil)))
    t))

(defun altodo--line-person-names ()
  "Return the names of the @persons of the current line, or nil.
A person is `@' after a space or at the beginning of the text, followed by the
name up to the next space, as in the dynamic filters.  Inline code spans are
excluded.  The text is the task body of a task line or the text of a `///'
line."
  (save-excursion
    (beginning-of-line)
    (let ((text (cond ((altodo--task-p) (altodo--line-task-body))
                      ((altodo--comment-p)
                       (substring-no-properties (match-string 2)))))
          (start 0)
          (names nil))
      (when text
        (setq text (altodo--mask-inline-code text))
        (while (string-match altodo--person-in-body-regex text start)
          (let ((name (match-string 1 text)))
            (unless (string-match-p "\\`[][]" name)
              (push name names)))
          (setq start (match-end 0))))
      (nreverse names))))

(defun altodo--line-has-person-p (person)
  "Return t if the current line has PERSON.
PERSON is a name such as \"john\" (without @), which is the whole name up to
the next space: `@john,' is the person \"john,\".  The case is ignored."
  (and (seq-some (lambda (name) (string-equal-ignore-case name person))
                 (altodo--line-person-names))
       t))

(defun altodo--line-has-any-person-p (persons)
  "Return t if current line has any of the PERSONS.
PERSONS should be a list of person strings (without @)."
  (catch 'found
    (dolist (person persons)
      (when (altodo--line-has-person-p person)
        (throw 'found t)))
    nil))

(defun altodo--line-date-value (kind)
  "Return the date of KIND on the current line as \"YYYY-MM-DD\", or nil.
KIND is `due' (\"-> DATE\") or `start' (\"DATE ->\").  The date is looked for
only on task lines and `///' comment lines (see `altodo--filter-date-line-p'),
excluding inline code spans, with the spaces that the format specification
requires, whatever `altodo-date-format' is."
  (save-excursion
    (beginning-of-line)
    (when (altodo--filter-date-line-p)
      (let* ((raw (buffer-substring-no-properties
                   (line-beginning-position) (line-end-position)))
             (line (altodo--mask-inline-code raw))
             (regex-info (altodo--date-regex-info))
             (regex (if (eq kind 'due)
                        (concat "\\(?:^\\| \\)-> " (nth 0 regex-info)
                                "\\(?: \\|$\\)")
                      (concat "\\(?:^\\| \\)" (nth 0 regex-info)
                              " ->\\(?: \\|$\\)"))))
        (when (string-match regex line)
          (format "%s-%s-%s"
                  (match-string (nth 2 regex-info) line)
                  (match-string (nth 3 regex-info) line)
                  (match-string (nth 4 regex-info) line)))))))


(defun altodo--line-due-date-value ()
  "Get due date from current line.
Returns date string (e.g., \"2026-01-31\") or nil."
  (altodo--line-date-value 'due))

(defun altodo--days-to-week-end ()
  "Return the number of days from today to the last day of this week.
The week starts on `altodo-week-start-day' (0 is Sunday, 1 is Monday).
If the variable is nil, the week starts on Sunday."
  (let ((today-wday (nth 6 (decode-time (current-time))))
        (week-start (or altodo-week-start-day 0)))
    (mod (- (+ week-start 6) today-wday) 7)))

(defun altodo--days-to-month-end ()
  "Return the number of days from today to the last day of this month."
  (let* ((today-decoded (decode-time (current-time)))
         (today-day (nth 3 today-decoded))
         (month (nth 4 today-decoded))
         (year (nth 5 today-decoded))
         (next-month (if (= month 12) 1 (1+ month)))
         (next-year (if (= month 12) (1+ year) year))
         ;; Start from noon so that a daylight saving time change cannot
         ;; move the result to the previous day.
         (last-day (nth 3 (decode-time
                           (time-subtract
                            (encode-time 0 0 12 1 next-month next-year)
                            (* 24 60 60))))))
    (- last-day today-day)))

(defconst altodo--due-date-specific-conditions
  (list (cons 'overdue (lambda (days-diff) (< days-diff 0)))
        (cons 'tomorrow (lambda (days-diff) (= days-diff 1))))
  "Alist of (CONDITION . PREDICATE) that only the due date has.
PREDICATE gets the days from today to the due date.")

(defconst altodo--start-date-specific-conditions
  (list (cons 'passed (lambda (days-diff) (< days-diff 0)))
        (cons 'tomorrow (lambda (days-diff) (= days-diff 1)))
        (cons 'not-yet (lambda (days-diff) (> days-diff 0))))
  "Alist of (CONDITION . PREDICATE) that only the start date has.
PREDICATE gets the days from today to the start date.")

(defun altodo--date-matches-condition-p (date condition specific-conditions)
  "Return non-nil if DATE matches CONDITION.
DATE is a string such as \"2026-01-31\".  CONDITION is a symbol, a date
string, or a list (before/after/between/within/past), as parsed by
`altodo--parse-date-condition'.  SPECIFIC-CONDITIONS is the alist of the
conditions that only the due date or only the start date has.  A DATE that
does not exist matches nothing."
  (let* ((date-time (altodo--parse-normalized-date date))
         (days-diff (and date-time (altodo--days-diff date-time)))
         (specific (and (symbolp condition)
                        (assq condition specific-conditions))))
    (when days-diff
      (if specific
          (funcall (cdr specific) days-diff)
        (pcase condition
          ('today (= days-diff 0))
          ('this-week
           (and (>= days-diff 0) (<= days-diff (altodo--days-to-week-end))))
          ('this-month
           (and (>= days-diff 0) (<= days-diff (altodo--days-to-month-end))))
          ((pred stringp) (string= date condition))
          (`(before ,limit) (string< date limit))
          (`(after ,limit) (string> date limit))
          (`(between ,start ,end)
           (and (not (string< date start)) (not (string> date end))))
          (`(within ,days) (and (>= days-diff 0) (<= days-diff days)))
          (`(past ,days) (>= (- days-diff) days))
          (`(recent ,days) (and (<= days-diff 0) (<= (- days-diff) days)))
          (_ nil))))))

(defun altodo--parse-date-condition (condition-str relative-conditions label)
  "Parse the date condition string CONDITION-STR.
RELATIVE-CONDITIONS is the list of the names that stand for themselves as
symbols, such as \"overdue\".  LABEL (\"due\", \"start\", or \"done\") is used
in the error message.  Return a symbol, a date string, or a list
\(before/after/between/within/past/recent).  The dates are written in
`altodo-date-format'.  Signal an error if CONDITION-STR is not a condition or
has a date that does not exist."
  (let ((expected (or altodo-date-format "YYYY-MM-DD")))
    (cond
     ((member condition-str relative-conditions) (intern condition-str))
     ((string-match "^\\(before\\|after\\):\\(.+\\)$" condition-str)
      (let ((kind (match-string 1 condition-str))
            (date-str (match-string 2 condition-str)))
        (unless (altodo--parse-date date-str)
          (error "Invalid date format in '%s' condition: %s (expected format: %s)"
                 kind date-str expected))
        (list (intern kind) (altodo--normalize-date-string date-str))))
     ((string-match "^between:\\(.+\\):\\(.+\\)$" condition-str)
      (let ((start-str (match-string 1 condition-str))
            (end-str (match-string 2 condition-str)))
        (unless (and (altodo--parse-date start-str) (altodo--parse-date end-str))
          (error "Invalid date format in 'between' condition (expected format: %s)"
                 expected))
        (let ((norm-start (altodo--normalize-date-string start-str))
              (norm-end (altodo--normalize-date-string end-str)))
          (when (string> norm-start norm-end)
            (error "Invalid 'between' date range: %s is after %s"
                   norm-start norm-end))
          (list 'between norm-start norm-end))))
     ((string-match "^\\(within\\|past\\|recent\\):\\([0-9]+\\)$" condition-str)
      (list (intern (match-string 1 condition-str))
            (string-to-number (match-string 2 condition-str))))
     ((altodo--parse-date condition-str)
      (altodo--normalize-date-string condition-str))
     (t (error "Invalid %s date condition: %s" label condition-str)))))

(defun altodo--due-date-matches-p (condition)
  "Check if current line\\='s due date matches CONDITION.
CONDITION: \\='overdue, \\='today, \\='tomorrow, \\='this-week, \\='this-month,
           string (date), or list (before/after/between/within/past).
Returns t if matches, nil otherwise."
  (let ((due-date (altodo--line-due-date-value)))
    (and due-date
         (altodo--date-matches-condition-p
          due-date condition altodo--due-date-specific-conditions))))

(defun altodo--parse-due-date-condition (condition-str)
  "Parse due date condition string CONDITION-STR.
Returns parsed condition (symbol, string, or list).
Supports altodo-date-format for date strings.
Signals error on invalid date format."
  (altodo--parse-date-condition
   condition-str
   '("overdue" "today" "tomorrow" "this-week" "this-month")
   "due"))


;; ========================================
;; Start date filter (start-date)
;; ========================================


(defun altodo--line-start-date-value ()
  "Get start date from current line.
Returns date string (e.g., \"2026-01-01\") or nil."
  (altodo--line-date-value 'start))

(defun altodo--start-date-matches-p (condition)
  "Check if current line\\='s start date matches CONDITION.
CONDITION: \\='passed, \\='today, \\='tomorrow, \\='not-yet, \\='this-week,
           \\='this-month,
           string (date), or list (before/after/between/within/past).
Returns t if matches, nil otherwise."
  (let ((start-date (altodo--line-start-date-value)))
    (and start-date
         (altodo--date-matches-condition-p
          start-date condition altodo--start-date-specific-conditions))))

(defun altodo--parse-start-date-condition (condition-str)
  "Parse start date condition string CONDITION-STR.
Returns parsed condition (symbol, string, or list).
Supports altodo-date-format for date strings.
Signals error on invalid date format."
  (altodo--parse-date-condition
   condition-str
   '("passed" "today" "tomorrow" "not-yet" "this-week" "this-month")
   "start"))


;; ========================================
;; Done date filter (done-date)
;; ========================================

(defconst altodo--done-date-specific-conditions
  (list (cons 'passed (lambda (days-diff) (< days-diff 0)))
        (cons 'tomorrow (lambda (days-diff) (= days-diff 1))))
  "Alist of (CONDITION . PREDICATE) specific to `done-date'.")

(defun altodo--line-done-date-value ()
  "Return the resolved local calendar date of `#done' on current line, or nil.
Returned as \"YYYY-MM-DD\" for task lines and `///' comment lines only."
  (when (altodo--filter-date-line-p)
    (let* ((value (altodo--line-done-tag-value))
           (time (and value (altodo--done-tag-time value))))
      (when time
        (format-time-string "%Y-%m-%d" time)))))

(defun altodo--done-date-matches-p (condition)
  "Check if current line\\='s `#done' date matches CONDITION.
Returns t if matches, nil otherwise."
  (let ((done-date (altodo--line-done-date-value)))
    (and done-date
         (altodo--date-matches-condition-p
          done-date condition altodo--done-date-specific-conditions))))

(defun altodo--parse-done-date-condition (condition-str)
  "Parse done date condition string CONDITION-STR.
Returns parsed condition (symbol, string, or list).
Signals error on invalid date format."
  (altodo--parse-date-condition
   condition-str
   '("passed" "today" "tomorrow" "this-week" "this-month")
   "done"))


(defun altodo--line-text-contains-p (text)
  "Return t if the current line has TEXT.
Return t if condition is true, nil otherwise."
  (save-excursion
    (beginning-of-line)
    (and (or (altodo--task-p) (altodo--comment-p))
         (re-search-forward (regexp-quote text) (line-end-position) t))))

(defun altodo--line-contains-regexp-p (regexp)
  "Return t if current line matches REGEXP."
  (save-excursion
    (beginning-of-line)
    (and (or (altodo--task-p) (altodo--comment-p))
         (re-search-forward regexp (line-end-position) t))))

(defun altodo--line-nest-level ()
  "Return the nesting level of current line.
Returns integer (number of indentation levels)."
  (save-excursion
    (beginning-of-line)
    (let ((indent (altodo--get-current-indent)))
      (/ indent altodo-indent-size))))

(defun altodo--line-nest-level-p (level)
  "Return t if current line has nesting LEVEL.
Returns t if condition is true, nil otherwise."
  (= (altodo--line-nest-level) level))

(defun altodo--line-cancelled-p ()
  "Return t if current line is a cancelled task, nil otherwise."
  (altodo--line-state-p altodo-state-cancelled))

(defun altodo--line-waiting-p ()
  "Return t if current line is a waiting task, nil otherwise."
  (altodo--line-state-p altodo-state-waiting))

(defun altodo--line-matches-regexp-at-point-p (regexp)
  "Return t if current line matches REGEXP.
Assumes point is at beginning of line."
  (and regexp
       (re-search-forward regexp (line-end-position) t)))

(defvar-local altodo--ancestor-cache nil
  "Parents and roots of the lines of this buffer, as (TICK . TABLE).
TABLE maps the beginning of a line to (PARENT . ROOT), the beginnings of
the lines of its parent task and its root task.  It is valid while TICK is
`buffer-chars-modified-tick'.")

(defun altodo--compute-ancestors ()
  "Return the table of `altodo--ancestor-cache', made in one pass.
The parent of a line is the nearest task above it that is indented less; the
root is the nearest task above it without indentation.  A heading ends the
tasks above it: a task under a heading does not have a parent from before the
heading."
  (let ((table (make-hash-table))
        (stack nil)
        (root nil))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (while (not (eobp))
          (let* ((position (point))
                 (indent (altodo--get-current-indent))
                 (task (altodo--task-p)))
            (cond
             ((and (altodo--heading-level) (altodo--line-heading-p))
              (setq stack nil
                    root nil))
             (t
              ;; STACK has the tasks above, the nearest first, each indented
              ;; less than the one before it.
              (when task
                (while (and stack (>= (car (car stack)) indent))
                  (pop stack)))
              (when (> indent 0)
                (let ((parent (seq-find (lambda (entry) (< (car entry) indent))
                                        stack)))
                  (when (or parent root)
                    (puthash position (cons (cdr parent) root) table))))
              (when task
                (push (cons indent position) stack)
                (when (= indent 0)
                  (setq root position)))))
            (forward-line 1)))))
    table))

(defun altodo--line-ancestors ()
  "Return (PARENT . ROOT) of the current line, or nil.
PARENT and ROOT are the beginnings of the lines of the parent task and the
root task (see `altodo--compute-ancestors').  The table is made again after
the buffer changes."
  (unless (and altodo--ancestor-cache
               (eql (car altodo--ancestor-cache) (buffer-chars-modified-tick)))
    (setq altodo--ancestor-cache
          (cons (buffer-chars-modified-tick) (altodo--compute-ancestors))))
  (gethash (line-beginning-position) (cdr altodo--ancestor-cache)))

(defun altodo--regexp-matches-line-at-p (regexp position)
  "Return non-nil if REGEXP matches the line at POSITION, or if POSITION is nil."
  (and position
       (save-excursion
         (goto-char position)
         (altodo--line-matches-regexp-at-point-p regexp))))

(defun altodo--line-parent-task-matches-regexp-p (regexp)
  "Return t if the parent task of the current line matches REGEXP.
The current line counts when it is a task that matches itself.  The parent
is the nearest task above that is indented less (not further up), and
REGEXP is searched in the whole text of its line.  A heading ends the
tasks above it.  Return nil if REGEXP is nil."
  (when regexp
    (save-excursion
      (or (and (altodo--task-p)
               (progn (beginning-of-line)
                      (altodo--line-matches-regexp-at-point-p regexp)))
          (altodo--regexp-matches-line-at-p
           regexp (car (altodo--line-ancestors)))))))

(defun altodo--line-root-parent-task-matches-regexp-p (regexp)
  "Return t if the root task of the current line matches REGEXP.
The root task is the nearest task above without indentation; the current line
counts when it is such a task.  A heading ends the tasks above it.  Return
nil if REGEXP is nil."
  (when regexp
    (save-excursion
      (or (and (= (altodo--get-current-indent) 0)
               (altodo--task-p)
               (progn (beginning-of-line)
                      (altodo--line-matches-regexp-at-point-p regexp)))
          (altodo--regexp-matches-line-at-p
           regexp (cdr (altodo--line-ancestors)))))))

(defun altodo--parse-tag-value-condition (condition-str)
  "Parse tag-value CONDITION-STR and return predicate function.

Supported formats:
  \"tag value\" - exact match
  \"tag (value1 value2)\" - OR match
  \"tag (> 5)\" - numeric comparison
  \"tag (< 10)\" - numeric comparison
  \"tag (= 5)\" - numeric comparison
  \"tag (>= 5)\" - numeric comparison
  \"tag (<= 10)\" - numeric comparison"
  (cond
   ;; Numeric comparison: tag (op value)
   ((string-match "^\\([^ ]+\\) (\\([<>=]+\\) \\([0-9.eE+-]+\\))$" condition-str)
    (let* ((tag (match-string 1 condition-str))
           (op-str (match-string 2 condition-str))
           (value-str (match-string 3 condition-str))
           (op (intern op-str))
           (value (altodo--string-to-valid-number value-str)))
      (unless (and (memq op '(> < = >= <=)) value)
        (error "Invalid tag-value condition: %s (use OP NUMBER with >, <, =, >= or <=)"
               condition-str))
      (lambda () (altodo--line-has-tag-value-numeric-p tag op value))))

   ;; A condition with an operator that is not "tag (OP NUMBER)" is an error,
   ;; not a list of values: "(!= 5)" and "(> abc)".
   ((string-match-p "^[^ ]+ ([<>=!]" condition-str)
    (error "Invalid tag-value condition: %s (use OP NUMBER with >, <, =, >= or <=)"
           condition-str))

   ;; Multiple values OR: tag (value1 value2 ...)
   ((string-match "^\\([^ ]+\\) (\\([^)]+\\))$" condition-str)
    (let* ((tag (match-string 1 condition-str))
           (values-str (match-string 2 condition-str))
           (values (split-string values-str)))
      (lambda () (altodo--line-has-tag-value-any-p tag values))))

   ;; Exact match: tag value
   ((string-match "^\\([^ ]+\\) \\(.+\\)$" condition-str)
    (let ((tag (match-string 1 condition-str))
          (value (match-string 2 condition-str)))
      (lambda () (altodo--line-has-tag-value-p tag value))))

   (t (error "Invalid tag-value condition: %s" condition-str))))

;; ============================================================================
;; DSL Pattern Helpers
;; ============================================================================

(defun altodo--simple-pattern-p (pattern)
  "Return t if PATTERN is a valid simple pattern.
Returns t if condition is true, nil otherwise."
  (member pattern altodo--dsl-simple-patterns))

(defun altodo--logic-operator-p (string)
  "Return t if STRING begins with a logic operator (and:, or:, not:).
Return t if condition is true, nil otherwise."
  (string-match-p (concat "^" altodo--dsl-logic-operators-regex) string))

;; ============================================================================
;; DSL Pattern Compiler
;; ============================================================================

(defun altodo--split-logic-args (args-string)
  "Split ARGS-STRING by top-level commas only.
Handles multiple logic operators at the same level.

Supports:
- Simple patterns: \"done,priority,cancelled\" → (\"done\" \"priority\"
\"cancelled\")
- Single logic operator: \"and:done,priority\" → (\"and:done,priority\")
- Multiple same-level operators: \"and:done,priority,and:cancelled,star\"
  → (\"and:done,priority\" \"and:cancelled,star\")

Limitations:
- Nested logic operators are NOT split: \"or:and:done,priority,cancelled\"
  → (\"or:and:done,priority,cancelled\") - treated as single element
- Deep nesting (2+ levels) is not supported"
  (let ((result nil)
        (i 0)
        (len (length args-string))
        (in-logic nil))
    (while (< i len)
      (cond
       ;; Found logic operator at start (not nested)
       ((and (not in-logic) (altodo--logic-operator-p (substring args-string i)))
        (setq in-logic t)
        (let* ((_ (string-match altodo--dsl-logic-operators-regex (substring args-string i)))
               (op-len (length (match-string 0 (substring args-string i))))
               (after-op-start (+ i op-len))
               ;; Look for next logic operator at same level (after a comma)
               (next-op-pos (string-match (concat "," altodo--dsl-logic-operators-regex)
                                         (substring args-string after-op-start))))
          (if next-op-pos
              ;; Found next same-level operator
              (let ((end-pos (+ after-op-start next-op-pos)))
                (push (substring args-string i end-pos) result)
                (setq i (1+ end-pos))
                (setq in-logic nil))
            ;; No next same-level operator - consume until end
            (push (substring args-string i) result)
            (setq i len))))

       ;; Simple pattern - consume until comma or end
       (t
        (let ((comma-pos (string-match "," (substring args-string i))))
          (if comma-pos
              (progn
                (push (substring args-string i (+ i comma-pos)) result)
                (setq i (+ i comma-pos 1)))
            (push (substring args-string i) result)
            (setq i len))))))
    (nreverse result)))

(defconst altodo--dsl-expr-max-depth 64
  "Maximum nesting depth allowed for parenthesized DSL expressions.")

(defconst altodo--dsl-space-arg-types
  '("text" "regexp" "heading" "tag-value"
    "parent-task-regexp" "root-task-regexp" "multiline-comment-contains")
  "DSL argument types whose unquoted argument may contain spaces.")

(defun altodo--expr-quoted-has-op-after-p (str start)
  "Return non-nil if quoted arg at START in STR is followed by an expr token."
  (let ((len (length str))
        (i (1+ start))
        (closed nil))
    (while (and (< i len) (not closed))
      (let ((ch (aref str i)))
        (cond
         ((= ch ?\\) (setq i (+ i 2)))
         ((= ch ?\") (setq closed (1+ i)))
         (t (setq i (1+ i))))))
    (and closed
         (let ((rest (string-trim-left (substring str closed))))
           (and (not (string-empty-p rest))
                (or (string-prefix-p ")" rest)
                    (string-match-p "\\`\\(?:and\\|or\\)\\(?:[ \t(]\\|\\'\\)" rest)))))))

(defun altodo--expr-pattern-p (pattern)
  "Return non-nil if PATTERN should be parsed as a parenthesized expression."
  (let ((trimmed (string-trim pattern))
        (case-fold-search nil))
    (cond
     ((string-empty-p trimmed) nil)
     ((altodo--logic-operator-p trimmed) nil)
     ((or (string-prefix-p "(" trimmed)
          (string-match-p "\\`not[ \t(]" trimmed))
      t)
     ((string-match "\\`\\([^:]+\\):" trimmed)
      (let ((type (match-string 1 trimmed))
            (arg-start (match-end 0)))
        (if (member type altodo--dsl-space-arg-types)
            (and (< arg-start (length trimmed))
                 (= (aref trimmed arg-start) ?\")
                 (altodo--expr-quoted-has-op-after-p trimmed arg-start))
          (or (string-match-p "[()]" trimmed)
              (string-match-p "[ \t]+\\(?:and\\|or\\)[ \t(]" trimmed)))))
     (t
      (or (string-match-p "[()]" trimmed)
          (string-match-p "[ \t]+\\(?:and\\|or\\)[ \t(]" trimmed))))))

(defun altodo--tokenize-expr (str)
  "Tokenize parenthesized DSL expression STR into a list of tokens.
Tokens are symbols `lparen', `rparen', `and', `or', `not', or cons cells
`(atom . PATTERN-STRING)'."
  (let ((len (length str))
        (i 0)
        (tokens nil))
    (while (< i len)
      (let ((ch (aref str i)))
        (cond
         ((memq ch '(?\s ?\t ?\n ?\r))
          (setq i (1+ i)))
         ((= ch ?\()
          (push 'lparen tokens)
          (setq i (1+ i)))
         ((= ch ?\))
          (push 'rparen tokens)
          (setq i (1+ i)))
         (t
          (let ((chars nil)
                (has-quote nil))
            (while (and (< i len)
                        (not (memq (aref str i) '(?\s ?\t ?\n ?\r ?\( ?\)))))
              (let ((c (aref str i)))
                (if (= c ?\")
                    (progn
                      (setq has-quote t
                            i (1+ i))
                      (let ((closed nil))
                        (while (and (< i len) (not closed))
                          (let ((qc (aref str i)))
                            (cond
                             ((= qc ?\\)
                              (setq i (1+ i))
                              (unless (< i len)
                                (error "Unterminated escape in DSL expression: %s" str))
                              (push (aref str i) chars)
                              (setq i (1+ i)))
                             ((= qc ?\")
                              (setq closed t
                                    i (1+ i)))
                             (t
                              (push qc chars)
                              (setq i (1+ i))))))
                        (unless closed
                          (error "Unterminated quoted string in DSL expression: %s" str))))
                  (push c chars)
                  (setq i (1+ i)))))
            (let ((word (apply #'string (nreverse chars))))
              (cond
               ((and (not has-quote) (string= word "and")) (push 'and tokens))
               ((and (not has-quote) (string= word "or")) (push 'or tokens))
               ((and (not has-quote) (string= word "not")) (push 'not tokens))
               (t (push (cons 'atom word) tokens)))))))))
    (nreverse tokens)))

(defun altodo--normalize-single-pattern (pattern)
  "Normalize a single (non-logic) DSL PATTERN into canonical form."
  (cond
   ((altodo--simple-pattern-p pattern)
    (list 'simple pattern))
   ((string-match "^\\([^:]+\\):\\(.+\\)$" pattern)
    (list 'arg (match-string 1 pattern) (match-string 2 pattern)))
   (t (error "Invalid pattern: %s" pattern))))

(defun altodo--parse-expr-or (state depth)
  "Parse an OR expression from parser STATE at nesting DEPTH."
  (let ((left (altodo--parse-expr-and state depth))
        (items nil))
    (while (eq (car (car state)) 'or)
      (setcar state (cdr (car state)))
      (push (altodo--parse-expr-and state depth) items))
    (if items
        (list 'logic 'or (cons left (nreverse items)))
      left)))

(defun altodo--parse-expr-and (state depth)
  "Parse an AND expression from parser STATE at nesting DEPTH."
  (let ((left (altodo--parse-expr-not state depth))
        (items nil))
    (while (eq (car (car state)) 'and)
      (setcar state (cdr (car state)))
      (push (altodo--parse-expr-not state depth) items))
    (if items
        (list 'logic 'and (cons left (nreverse items)))
      left)))

(defun altodo--parse-expr-not (state depth)
  "Parse a NOT expression from parser STATE at nesting DEPTH."
  (if (eq (car (car state)) 'not)
      (progn
        (when (>= depth altodo--dsl-expr-max-depth)
          (error "DSL expression exceeds maximum nesting depth (%d)"
                 altodo--dsl-expr-max-depth))
        (setcar state (cdr (car state)))
        (list 'logic 'not (list (altodo--parse-expr-not state (1+ depth)))))
    (altodo--parse-expr-primary state depth)))

(defun altodo--parse-expr-primary (state depth)
  "Parse a primary expression from parser STATE at nesting DEPTH."
  (let ((tok (car (car state))))
    (cond
     ((null tok)
      (error "Unexpected end of DSL expression"))
     ((eq tok 'lparen)
      (when (>= depth altodo--dsl-expr-max-depth)
        (error "DSL expression exceeds maximum nesting depth (%d)"
               altodo--dsl-expr-max-depth))
      (setcar state (cdr (car state)))
      (let ((inner (altodo--parse-expr-or state (1+ depth))))
        (unless (eq (car (car state)) 'rparen)
          (error "Missing closing parenthesis in DSL expression"))
        (setcar state (cdr (car state)))
        inner))
     ((and (consp tok) (eq (car tok) 'atom))
      (setcar state (cdr (car state)))
      (let ((raw (cdr tok)))
        (if (altodo--logic-operator-p raw)
            (altodo--normalize-pattern raw)
          (altodo--normalize-single-pattern raw))))
     (t
      (error "Unexpected token in DSL expression: %S" tok)))))

(defun altodo--parse-expr-pattern (pattern)
  "Parse parenthesized DSL expression PATTERN into a normalized AST."
  (let* ((tokens (altodo--tokenize-expr pattern))
         (state (list tokens)))
    (unless tokens
      (error "Empty DSL expression"))
    (let ((ast (altodo--parse-expr-or state 0)))
      (when (car state)
        (error "Unexpected trailing token in DSL expression: %S"
               (car (car state))))
      ast)))

(defun altodo--normalize-pattern (pattern)
  "Normalize PATTERN string into a canonical form.

Returns a list:
  (simple \"pattern\") - simple pattern
  (arg \"type\" \"arg\") - argument pattern
  (logic op (\"p1\" \"p2\" ...)) - legacy logic pattern
  (logic op (ast1 ast2 ...)) - parenthesized logic expression AST"
  (cond
   ;; Simple pattern
   ((altodo--simple-pattern-p pattern)
    (list 'simple pattern))

   ;; Legacy logic pattern: op:p1,p2,...
   ((altodo--logic-operator-p pattern)
    (unless (string-match (concat "^" altodo--dsl-logic-operators-regex
                                  "\\(.+\\)$")
                          pattern)
      (error "The logic operator has no operands: %s" pattern))
    (let ((op (match-string 1 pattern))
          (args (match-string 2 pattern)))
      (let ((operands (mapcar #'string-trim (altodo--split-logic-args args))))
        (when (or (member "" operands) (string-suffix-p "," args))
          (error "The logic operator has an empty operand: %s" pattern))
        (when (and (string= op "not") (> (length operands) 1))
          (error "The 'not' operator accepts only one operand: %s" pattern))
        (list 'logic (intern op) operands))))

   ;; Parenthesized logical expression
   ((altodo--expr-pattern-p pattern)
    (altodo--parse-expr-pattern pattern))

   ;; Pattern with an argument: type:arg
   ((string-match "^\\([^:]+\\):\\(.+\\)$" pattern)
    (let ((type (match-string 1 pattern))
          (arg (match-string 2 pattern)))
      (list 'arg type arg)))

   (t (error "Invalid pattern: %s" pattern))))

(defun altodo--validate-pattern (normalized)
  "Validate NORMALIZED pattern.

Returns t if valid, nil otherwise."
  (pcase normalized
    (`(simple ,p)
     (altodo--simple-pattern-p p))

    (`(arg ,type ,_)
     (and (member type altodo--dsl-arg-types) t))

    (`(logic ,op ,args)
     (and (member op '(and or not))
          (consp args)
          (or (not (eq op 'not)) (= (length args) 1))
          (cl-every (lambda (item)
                      (or (stringp item)
                          (altodo--validate-pattern item)))
                    args)))

    (_ nil)))

(defun altodo--line-heading-p ()
  "Return non-nil if the current line is a heading (ATX or Setext title)."
  (and (not (looking-at "^[ \t]*$"))
       (not (altodo--task-p))
       (not (altodo--comment-p))
       (not (altodo--multiline-comment-p))
       (altodo--heading-level)
       ;; A line in a fenced code block, such as "# comment" of a shell
       ;; script, is not a heading.
       (not (altodo--in-fenced-code-block-p))
       t))

(defun altodo--line-empty-p ()
  "Return non-nil if the current line is empty or has only spaces."
  (save-excursion
    (beginning-of-line)
    (looking-at "[ \t]*$")))

(defun altodo--split-multi-arg (arg)
  "Split the argument ARG of a multi-value pattern into a list of strings.
The values are separated by commas or vertical bars.  A comma cannot be used
inside a logic operation, where it separates the operands; use a bar there."
  (split-string arg "[,|]" t "[ \t]+"))

(defun altodo--compile-any-of-simple-patterns (names allowed type)
  "Return a predicate that is true if any simple pattern in NAMES matches.
ALLOWED is the list of the simple patterns that TYPE accepts.  Signal an
error if NAMES is empty or has a name that is not in ALLOWED."
  (unless names
    (error "No value for %s" type))
  (dolist (name names)
    (unless (member name allowed)
      (error "Unknown value for %s: %s (expected one of: %s)"
             type name (string-join allowed ", "))))
  (let ((predicates (mapcar (lambda (name)
                              (altodo--compile-normalized-pattern
                               (list 'simple name)))
                            names)))
    (lambda ()
      (cl-some #'funcall predicates))))

(defun altodo--check-regexp (regexp type)
  "Signal an error if REGEXP, the argument of the pattern TYPE, is invalid.
The error is reported when the pattern is compiled, not on every line."
  (condition-case nil
      (string-match-p regexp "")
    (invalid-regexp
     (error "Invalid regexp for %s: %s" type regexp))))

(defun altodo--compile-normalized-pattern (normalized)
  "Compile NORMALIZED pattern into a predicate function.

Returns a lambda function that returns t/nil."
  (pcase normalized
    ;; Simple pattern
    (`(simple ,p)
     (pcase p
       ("done" #'altodo--line-done-p)
       ("progress" #'altodo--line-progress-p)
       ("waiting" #'altodo--line-waiting-p)
       ("open" #'altodo--line-open-p)
       ("cancelled" #'altodo--line-cancelled-p)
       ("priority" #'altodo--line-has-priority-p)
       ("star" #'altodo--line-has-star-p)
       ("has-multiline-comment" #'altodo--line-has-multiline-comment-p)
       ("task" #'altodo--task-p)
       ("comment" #'altodo--comment-p)
       ("multiline-comment" #'altodo--multiline-comment-p)
       ("heading" #'altodo--line-heading-p)
       ("empty-line" #'altodo--line-empty-p)
       ("any-line" #'always)
       (_ (error "Unknown simple pattern: %s" p))))

    ;; Pattern with an argument
    (`(arg ,type ,arg)
     (pcase type
       ("tag" (lambda () (altodo--line-has-tag-p arg)))
       ("person" (lambda () (altodo--line-has-person-p arg)))
       ("priority" (altodo--parse-priority-condition arg))
       ("text" (lambda () (altodo--line-text-contains-p arg)))
       ("regexp" (altodo--check-regexp arg type)
        (lambda () (altodo--line-contains-regexp-p arg)))
       ("level" (unless (string-match-p "\\`[0-9]+\\'" arg)
                  (error "The level must be a non-negative integer: %s" arg))
        (let ((level (string-to-number arg)))
          (lambda () (altodo--line-nest-level-p level))))
       ("heading" (progn
                    (altodo--check-regexp arg type)
                    (lambda ()
                      (altodo--line-in-heading-range-with-filter-p
                       arg t 'only-tasks))))
       ("multiline-comment-contains"
        (altodo--check-regexp arg type)
        (lambda () (altodo--multiline-comment-contains-regexp-p arg)))
       ;; Parse the condition once here, so that an invalid condition is
       ;; reported when the pattern is compiled, not on every line.
       ("due-date" (let ((condition (altodo--parse-due-date-condition arg)))
                     (lambda () (altodo--due-date-matches-p condition))))
       ("start-date" (let ((condition (altodo--parse-start-date-condition arg)))
                       (lambda () (altodo--start-date-matches-p condition))))
       ("done-date" (let ((condition (altodo--parse-done-date-condition arg)))
                      (lambda () (altodo--done-date-matches-p condition))))
       ("tag-value" (altodo--parse-tag-value-condition arg))
       ("state-any" (altodo--compile-any-of-simple-patterns
                     (altodo--split-multi-arg arg)
                     '("done" "progress" "waiting" "open" "cancelled")
                     type))
       ("has-any-flag" (altodo--compile-any-of-simple-patterns
                        (altodo--split-multi-arg arg) '("priority" "star") type))
       ("has-any-tag" (let ((tags (altodo--split-multi-arg arg)))
                        (lambda () (altodo--line-has-any-tag-p tags))))
       ("has-all-tags" (let ((tags (altodo--split-multi-arg arg)))
                         (lambda () (altodo--line-has-all-tags-p tags))))
       ("has-any-person" (let ((persons (altodo--split-multi-arg arg)))
                           (lambda () (altodo--line-has-any-person-p persons))))
       ("parent-task-regexp"
        (altodo--check-regexp arg type)
        (lambda () (altodo--line-parent-task-matches-regexp-p arg)))
       ("root-task-regexp"
        (altodo--check-regexp arg type)
        (lambda () (altodo--line-root-parent-task-matches-regexp-p arg)))
       (_ (error "Unknown arg type: %s" type))))

    ;; Logic pattern
    (`(logic ,op ,args)
     (let ((preds
            (mapcar (lambda (arg)
                      (if (stringp arg)
                          (let ((sub (altodo--normalize-pattern arg)))
                            (unless (altodo--validate-pattern sub)
                              (error "Invalid pattern structure: %S" sub))
                            (altodo--compile-normalized-pattern sub))
                        (altodo--compile-normalized-pattern arg)))
                    args)))
       (pcase op
         ('and (lambda ()
                 (catch 'found
                   (dolist (pred preds t)
                     (unless (funcall pred)
                       (throw 'found nil))))))
         ('or (lambda ()
                (catch 'found
                  (dolist (pred preds nil)
                    (when (funcall pred)
                      (throw 'found t))))))
         ('not (progn
                 (when (/= (length preds) 1)
                   (error "The 'not' operator accepts only one operand"))
                 (let ((pred (car preds)))
                   (lambda () (not (funcall pred))))))
         (_ (error "Unknown logic operator: %s" op)))))

    (_ (error "Invalid normalized pattern: %s" normalized))))

(defun altodo--compile-simple-pattern (pattern)
  "Compile PATTERN with error handling.

Returns a lambda function.  On error, returns a fallback lambda that matches
nothing."
  (condition-case err
      (let ((normalized (altodo--normalize-pattern pattern)))
        (unless (altodo--validate-pattern normalized)
          (error "Invalid pattern structure: %s" normalized))
        (altodo--compile-normalized-pattern normalized))
    (error (message "Failed to compile pattern '%s': %s" pattern err)
           (lambda () nil))))


(defun altodo--reset-indent-flags ()
  "Reset all indent tracking flags."
  (setq altodo--last-indent-action nil
        altodo--last-indent-line nil
        altodo--original-indent nil))

(defun altodo--get-multiline-comment-lines ()
  "Get list of line numbers for multiline comments following current line.
Returns nil if no multiline comments follow."
  (save-excursion
    (let ((lines nil))
      (forward-line 1)
      ;; Decide from the text, not from a text property set by font-lock,
      ;; so that the result does not depend on what is fontified.
      (while (and (not (eobp))
                  (altodo--multiline-comment-p))
        (push (line-number-at-pos) lines)
        (forward-line 1))
      (nreverse lines))))

(defun altodo--indent-multiline-comments (lines indent-delta)
  "Indent multiline comment LINES by INDENT-DELTA spaces."
  (save-excursion
    (dolist (line-num lines)
      (goto-char (point-min))
      (forward-line (1- line-num))
      (let ((current-indent (altodo--get-current-indent)))
        (altodo--set-line-indent (max 0 (+ current-indent indent-delta)))))))

(defun altodo-indent-line ()
  "Indent current line for altodo-mode with smart task hierarchy."
  (interactive)
  (let* ((current-line (line-number-at-pos))
         (current-indent (altodo--get-current-indent))
         (point-pos (current-column)))
    (back-to-indentation)
    (let* ((cur-pos (current-column))
           (new-indent
            (cond
             ;; Task line or single-line comment line
             ((or (altodo--task-p) (altodo--comment-p))
              (altodo--indent-task-or-comment current-line current-indent))
             ;; Multi-line comment line
             ((altodo--multiline-comment-p)
              (altodo--indent-multiline-comment current-indent))
             ;; Others: the standard behavior of markdown-mode
             (t
              (altodo--reset-indent-flags)
              ;; `markdown-cycle' falls back to `indent-line-function', which
              ;; is this function; bind it to the Markdown one to avoid an
              ;; endless recursion.
              (let ((indent-line-function
                     (if (fboundp 'markdown-indent-line)
                         #'markdown-indent-line
                       #'indent-relative)))
                (if (fboundp 'markdown-cycle)
                    (markdown-cycle)
                  (indent-for-tab-command)))
              nil))))
      (when new-indent
        (let* ((indent-delta (- new-indent current-indent))
               ;; Collect the comment lines before changing the indentation:
               ;; they are a comment only while they are indented by 4 spaces
               ;; more than this line.
               (multiline-lines (when (and (or (altodo--task-p)
                                               (altodo--comment-p))
                                           (/= indent-delta 0))
                                  (altodo--get-multiline-comment-lines))))
          ;; Indent the current line
          (altodo--set-line-indent new-indent)
          ;; Indent the multi-line comment with it (for a task or `///' line only)
          (when multiline-lines
            (altodo--indent-multiline-comments multiline-lines indent-delta))
          (move-to-column (max (+ point-pos (- new-indent cur-pos)) 0)))))))

(defun altodo--indent-task-or-comment (current-line current-indent)
  "Calculate indent for task or comment line.
CURRENT-LINE is the line number, CURRENT-INDENT is current indentation."
  (let ((normalized (altodo--normalize-indent current-indent)))
    (if (/= normalized current-indent)
        ;; Irregular indentation: normalize (G1, G2)
        (altodo--normalize-irregular-indent current-indent normalized)
      ;; Regular indentation: step control (G3-G8)
      (altodo--smart-indent current-line current-indent))))

(defun altodo--normalize-irregular-indent (_current-indent normalized)
  "Normalize irregular indent considering previous line.
CURRENT-INDENT is current indentation, NORMALIZED is normalized value."
  (altodo--reset-indent-flags)
  (if (altodo--previous-line-empty-p)
      ;; G1: the previous line is empty: indentation 0
      0
    ;; G2: the previous line is a task or comment: at most previous + 4
    (let ((prev-indent (altodo--get-previous-task-indent)))
      (min normalized (+ prev-indent altodo-indent-size)))))

(defun altodo--smart-indent (current-line current-indent)
  "Smart indent control for task/comment line.
CURRENT-LINE is the line number, CURRENT-INDENT is current indentation."
  (cond
   ;; G3: the previous line is empty: indentation 0
   ((altodo--previous-line-empty-p)
    (altodo--reset-indent-flags)
    0)
   ;; G6-G8: consecutive TAB
   ((and (eq altodo--last-indent-line current-line) altodo--last-indent-action)
    (or (altodo--cycle-indent current-indent)
        ;; When nil is returned: handle it as the first TAB
        (altodo--initial-indent current-indent)))
   ;; G4, G5: the first TAB
   (t
    (altodo--initial-indent current-indent))))

(defun altodo--cycle-indent (current-indent)
  "Handle cyclic indent for consecutive TAB presses.
CURRENT-INDENT is current indentation."
  (pcase altodo--last-indent-action
    ;; Second: back to the original
    ('increase
     (setq altodo--last-indent-action 'same)
     altodo--original-indent)
    ;; Third: decrease
    ('same
     (if (> current-indent 0)
         (progn
           (setq altodo--last-indent-action 'decrease)
           (max 0 (- current-indent altodo-indent-size)))
       ;; Reset when the indentation is 0
       (altodo--reset-indent-flags)
       nil))
    ;; Fourth: keep decreasing or go back to the original
    ('decrease
     (if (> current-indent 0)
         ;; Keep decreasing
         (progn
           (setq altodo--last-indent-action 'decrease)
           (max 0 (- current-indent altodo-indent-size)))
       ;; Indentation 0: back to the original
       (setq altodo--last-indent-action 'back)
       altodo--original-indent))
    ;; Fifth: reset
    ('back
     (altodo--reset-indent-flags)
     nil)))

(defun altodo--initial-indent (current-indent)
  "Handle initial TAB press for task/comment line.
CURRENT-INDENT is current indentation."
  (cond
   ;; First line of the file: indentation 0
   ((= (line-number-at-pos) 1)
    (altodo--reset-indent-flags)
    0)
   ;; Look at the previous line
   (t
    (let ((prev-task-pos (altodo--find-previous-task-line)))
      (cond
       ;; No previous line: indentation 0
       ((null prev-task-pos)
        (altodo--reset-indent-flags)
        0)
       ;; There is a previous line: check whether it can be increased
       (t
        (let ((prev-indent (altodo--get-line-indent prev-task-pos)))
          (cond
           ;; Deeper than the previous line: decrease
           ((> current-indent prev-indent)
            (setq altodo--last-indent-action 'increase
                  altodo--original-indent current-indent
                  altodo--last-indent-line (line-number-at-pos))
            (max 0 (- current-indent altodo-indent-size)))
           ;; Can be increased (within previous + 8)
           ((<= (+ current-indent altodo-indent-size) (+ prev-indent (* 2 altodo-indent-size)))
            (setq altodo--last-indent-action 'increase
                  altodo--original-indent current-indent
                  altodo--last-indent-line (line-number-at-pos))
            (+ current-indent altodo-indent-size))
           ;; Cannot be increased: keep
           (t
            (altodo--reset-indent-flags)
            current-indent)))))))))

(defun altodo--indent-multiline-comment (current-indent)
  "Calculate indent for multiline comment line.
CURRENT-INDENT is current indentation."
  (let ((normalized (altodo--normalize-indent current-indent)))
    (if (/= normalized current-indent)
        ;; Irregular indentation: normalize
        (progn
          (altodo--reset-indent-flags)
          (if (altodo--previous-line-empty-p)
              0
            (let ((prev-indent (altodo--get-previous-task-indent)))
              (min normalized (+ prev-indent altodo-indent-size)))))
      ;; G9: regular indentation: keep
      normalized)))

(defun altodo-enter ()
  "Handle RET key in altodo-mode."
  (interactive)
  ;; SKK compatibility: similar to skk-wrap-newline-command
  ;; See: https://github.com/skk-dev/ddskk/issues/176
  (cond
   ;; SKK is in conversion mode
   ((and altodo-skk-wrap-newline
         (boundp 'skk-henkan-mode)
         skk-henkan-mode)
    (when (fboundp 'skk-kakutei)
      (skk-kakutei))
    ;; If skk-egg-like-newline is nil, execute normal processing
    (unless (and (boundp 'skk-egg-like-newline)
                 skk-egg-like-newline)
      (altodo-enter-internal)))
   ;; Normal case
   (t
    (altodo-enter-internal))))

(defun altodo-enter-internal ()
  "Internal function for altodo-enter processing."
  (cond
   ;; Empty task line: remove the task marker and break the line
   ((altodo--empty-task-line-p)
    (let ((indent (altodo--empty-task-line-p)))
      (delete-region (line-beginning-position) (line-end-position))
      (insert indent)
      (newline)))
   ;; Task or single-line comment line: insert an empty task
   ((or (altodo--task-p) (altodo--comment-p))
    (altodo--reset-indent-flags)
    (altodo-add-task))
   ;; Multi-line comment line: continue with the same indentation
   ((altodo--multiline-comment-p)
    (altodo--reset-indent-flags)
    (let ((indent (altodo--get-current-indent)))
      (end-of-line)
      (newline)
      (indent-to indent)))
   ;; Others: the standard behavior of markdown-mode
   (t
    (if (fboundp 'markdown-enter-key)
        (markdown-enter-key)
      (newline-and-indent)))))

(defun altodo--subtree-end ()
  "Return the end of the last line of the subtree of the current line.
The subtree is the current line and the lines after it that are indented
more: its multi-line comment, `///' lines and child tasks.  A blank line
belongs to it only when a line indented more follows."
  (let ((indent (altodo--get-current-indent))
        (end (line-end-position)))
    (save-excursion
      (forward-line 1)
      (while (and (not (eobp))
                  (let ((blank (looking-at "[ ]*$"))
                        (line-indent (altodo--get-current-indent)))
                    (cond
                     ((> line-indent indent) (setq end (line-end-position)) t)
                     (blank t))))
        (forward-line 1)))
    end))

(defun altodo-add-task (&optional indent-deeper)
  "Add a new task after the current task, its comments and its subtasks.
The new task has the indentation of the current line.  If INDENT-DEEPER is
non-nil, add it as the last subtask (one level deeper)."
  (interactive)
  (if (or (altodo--task-p) (altodo--comment-p))
      (let ((indent (altodo--get-current-indent)))
        (goto-char (altodo--subtree-end))
        (newline)
        (indent-to (if indent-deeper
                       (+ indent altodo-indent-size)
                     indent))
        (insert "[ ] "))
    (message "Not on a task or comment line")))

(defun altodo-add-subtask ()
  "Add a new subtask as the last child (indented one level deeper)."
  (interactive)
  (if (or (altodo--task-p) (altodo--comment-p))
      (altodo-add-task t)
    (message "Not on a task or comment line")))

(defun altodo-toggle-comment ()
  "Toggle between task and comment."
  (interactive)
  (save-excursion
    (beginning-of-line)
    (cond
     ((looking-at altodo-task-regex)
      ;; Group 1 is the indentation.  Group 3 starts with the space after
      ;; the state mark, if any.
      (let ((new-text (save-match-data
                        (concat (match-string 1) altodo-comment-marker " "
                                (string-trim-left (match-string 3))))))
        (replace-match new-text nil t)))
     ((looking-at altodo-comment-regex)
      (replace-match "\\1[ ] \\2" nil nil)))))

;; === Flags ===
;; A task or `///' line can have a star flag (+) and a priority flag (!, !!,
;; !!!) together, in either order, each followed by one space.  The commands
;; write the star first.

(defun altodo--parse-flags (content)
  "Split CONTENT into its leading flags and the rest.
Return (STAR PRIORITY REST).  STAR is non-nil with a star flag, PRIORITY
is the level (1 to 3) or nil, and REST is the text after the flags.
A flag is the star or a run of the priority character, followed by a
space.  The order does not matter, and each kind counts once."
  (let ((pos (if (string-match "\\`[ \t]*" content) (match-end 0) 0))
        (regex (concat "\\(" (regexp-quote altodo-flag-star) "\\|"
                       (regexp-quote altodo-flag-priority) "+\\) "))
        (star nil)
        (priority nil)
        (done nil))
    (while (and (not done)
                (string-match regex content pos)
                (= (match-beginning 0) pos))
      (let ((flag (match-string 1 content)))
        (cond
         ((and (string= flag altodo-flag-star) (not star))
          (setq star t pos (match-end 0)))
         ((and (not (string= flag altodo-flag-star)) (not priority))
          (setq priority (min (length flag) 3) pos (match-end 0)))
         (t (setq done t)))))
    (list star priority (substring content pos))))

(defun altodo--format-flags (star priority rest)
  "Return the flags STAR and PRIORITY followed by REST, separated by spaces."
  (mapconcat #'identity
             (delq nil (list (and star altodo-flag-star)
                             (and priority
                                  (make-string priority
                                               (string-to-char
                                                altodo-flag-priority)))
                             (and (not (string-empty-p rest)) rest)))
             " "))



(defun altodo--has-star-flag-p (str)
  "Return t if STR has star flag (+)."
  (and (nth 0 (altodo--parse-flags str)) t))


(defun altodo--replace-flags (transform)
  "Rewrite the flags of the task or comment line at point.
TRANSFORM is called with the star, the priority and the rest of the line,
and returns the new content.  Return non-nil if the line was changed."
  (save-excursion
    (beginning-of-line)
    (cond
     ((looking-at altodo-task-regex)
      (let* ((indent (match-string 1))
             (state (match-string 2))
             (parsed (save-match-data (altodo--parse-flags (match-string 3))))
             (new (save-match-data (apply transform parsed))))
        (replace-match (format "%s[%s]%s" indent (or state " ")
                               (if (string-empty-p new) "" (concat " " new))))
        t))
     ((looking-at altodo-comment-regex)
      (let* ((indent (match-string 1))
             (parsed (save-match-data (altodo--parse-flags (match-string 2))))
             (new (save-match-data (apply transform parsed))))
        (replace-match (format "%s%s%s" indent altodo-comment-marker
                               (if (string-empty-p new) "" (concat " " new))))
        t))
     (t (message "Not on a task or comment line") nil))))

(defun altodo--set-priority-flag (level)
  "Set priority flag to LEVEL (1-3) on current line.
The star flag is kept.  If the line already has LEVEL, remove the priority
flag, as `altodo-toggle-star-flag' does for the star."
  (altodo--replace-flags
   (lambda (star priority rest)
     (altodo--format-flags star (unless (eql priority level) level) rest))))

(defun altodo-set-priority-1 ()
  "Set priority flag to level 1 (!), or remove it if it is level 1."
  (interactive)
  (altodo--set-priority-flag 1))

(defun altodo-set-priority-2 ()
  "Set priority flag to level 2 (!!), or remove it if it is level 2."
  (interactive)
  (altodo--set-priority-flag 2))

(defun altodo-set-priority-3 ()
  "Set priority flag to level 3 (!!!), or remove it if it is level 3."
  (interactive)
  (altodo--set-priority-flag 3))

(defun altodo-toggle-star-flag ()
  "Toggle star flag (+) on current task or comment line.
The priority flag is kept."
  (interactive)
  (altodo--replace-flags
   (lambda (star priority rest)
     (altodo--format-flags (not star) priority rest)))
  nil)

(defun altodo-start-multiline-comment ()
  "Start a multiline comment at current indentation level + 4."
  (interactive)
  (if (or (altodo--task-p) (altodo--comment-p))
      (let ((indent (altodo--get-current-indent)))
        (end-of-line)
        (newline)
        (indent-to (+ indent altodo-indent-size)))
    (message "Not on a task or comment line")))

;;; Auto-mode

;;;###autoload
(add-to-list 'auto-mode-alist '("\\.altodo\\'" . altodo-mode))


;;; Done Task Movement

(defcustom altodo-done-file-prefix "_done"
  "String appended to the base file name to make the done file name.\nThe default \"_done\" makes `notes.altodo' use `notes_done.altodo'.\nThe name says \"prefix\", but the string comes after the base name."
  :type 'string
  :group 'altodo)

(defcustom altodo-auto-move-interval 3600
  "Interval in seconds for auto-moving done tasks (default: 3600 = 1 hour).
Must be a positive number."
  :type 'natnum
  :group 'altodo)

(defcustom altodo-auto-save-after-move nil
  "Whether to save buffer after auto-moving done tasks."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-auto-move-skip-done-files t
  "Whether to skip done files when auto-moving tasks."
  :type 'boolean
  :group 'altodo)

(defcustom altodo-show-auto-move-in-mode-line t
  "Whether to show auto-move status in mode line."
  :type 'boolean
  :group 'altodo)

(defvar altodo--auto-move-timer nil
  "Timer for auto-moving done tasks.")

(defun altodo--is-done-file-p ()
  "Check if current buffer is a done file.
Returns t if condition is true, nil otherwise."
  (when (buffer-file-name)
    (let ((basename (file-name-sans-extension (file-name-nondirectory (buffer-file-name)))))
      (string-suffix-p altodo-done-file-prefix basename))))

(defun altodo--auto-move-all-buffers ()
  "Move done tasks in all altodo-mode buffers."
  (dolist (buf (buffer-list))
    (with-current-buffer buf
      (when (and (eq major-mode 'altodo-mode)
                 buffer-file-name
                 (or (not altodo-auto-move-skip-done-files)
                     (not (altodo--is-done-file-p))))
        ;; An error in one buffer must not stop the other buffers.
        (condition-case err
            (altodo-move-all-done-tasks altodo-auto-save-after-move)
          (error
           (message "altodo: auto-move skipped %s: %s" (buffer-name)
                    (error-message-string err))))))))

(defun altodo-toggle-auto-move-timer ()
  "Toggle auto-move timer for done tasks."
  (interactive)
  (if altodo--auto-move-timer
      (altodo-stop-auto-move-timer)
    (altodo-start-auto-move-timer)))

(defun altodo-start-auto-move-timer ()
  "Start auto-move timer for done tasks."
  (interactive)
  (unless (and (numberp altodo-auto-move-interval)
               (> altodo-auto-move-interval 0))
    (user-error "The value of altodo-auto-move-interval must be a positive number: %S"
                altodo-auto-move-interval))
  (when altodo--auto-move-timer
    (cancel-timer altodo--auto-move-timer))
  (setq altodo--auto-move-timer
        (run-with-timer altodo-auto-move-interval altodo-auto-move-interval
                        #'altodo--auto-move-all-buffers))
  (force-mode-line-update t)
  (message "altodo: Auto-move timer started (interval: %d seconds)" altodo-auto-move-interval))

(defun altodo-stop-auto-move-timer ()
  "Stop auto-move timer for done tasks."
  (interactive)
  (when altodo--auto-move-timer
    (cancel-timer altodo--auto-move-timer)
    (setq altodo--auto-move-timer nil)
    (force-mode-line-update t)
    (message "altodo: Auto-move timer stopped")))

(defun altodo--get-done-file-path ()
  "Get the path to the done file for current buffer."
  (let* ((current-file (buffer-file-name))
         (dir (file-name-directory current-file))
         (base (file-name-sans-extension (file-name-nondirectory current-file)))
         (ext (file-name-extension current-file t))
         (done-file (concat dir base altodo-done-file-prefix ext)))
    done-file))

(defun altodo--is-done-or-cancelled-task ()
  "Check if current line is a done [x] or cancelled [~] task."
  (save-excursion
    (beginning-of-line)
    (let ((case-fold-search nil))
      (when (and (not (altodo--in-fenced-code-block-p))
                 (looking-at altodo-task-regex))
        (let ((state (match-string 2)))
          (or (string= state altodo-state-done)
              (string= state altodo-state-cancelled)))))))

(defun altodo--collect-heading-tree ()
  "Return list of headings in buffer outside fenced code blocks.
Each item is a vector: [LEVEL TEXT LINE-START CONTENT-START SECTION-END
DIRECT-END PATH].  Setext headings are normalized to level 1 or 2.
SECTION-END is the start of the next heading of the same or higher level;
DIRECT-END is the start of the next heading of any level.  PATH is a list
of (LEVEL . TEXT) from the outermost ancestor heading to this heading."
  (let ((entries nil)
        (stack nil)
        (prev nil))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((level (altodo--heading-level)))
            (when (and level (altodo--line-heading-p))
              (let* ((line-start (line-beginning-position))
                     (is-atx (looking-at "^ \\{0,3\\}#+[ \t]+\\(.+\\)$"))
                     (text (string-trim
                            (if is-atx
                                (match-string-no-properties 1)
                              (buffer-substring-no-properties
                               line-start (line-end-position)))))
                     (content-start (if is-atx
                                        (line-beginning-position 2)
                                      (line-beginning-position 3))))
                (when prev
                  (aset prev 5 line-start))
                (while (and stack (<= level (aref (car stack) 0)))
                  (aset (pop stack) 4 line-start))
                (let* ((parent-path (and stack (aref (car stack) 6)))
                       (path (append parent-path (list (cons level text))))
                       (node (vector level text line-start content-start
                                     (point-max) (point-max) path)))
                  (push node entries)
                  (push node stack)
                  (setq prev node)))))
          (forward-line 1))))
    (nreverse entries)))

(defun altodo--get-task-heading-path (&optional tree)
  "Return heading hierarchy path for the current line as list of (LEVEL . TEXT).
Uses precomputed TREE from `altodo--collect-heading-tree' when provided.
Returns nil if the line is not under any heading."
  (let ((pos (line-beginning-position))
        (nodes (or tree (altodo--collect-heading-tree)))
        (best nil))
    (dolist (node nodes)
      (when (and (<= (aref node 3) pos)
                 (< pos (aref node 4)))
        (setq best (aref node 6))))
    best))

(defun altodo--get-task-heading ()
  "Get the nearest heading for current task outside fenced code blocks.
Supports ATX and Setext headings (normalized to ATX marks).
Returns (HEADING-MARKS . HEADING-TEXT) or nil if no heading found."
  (let ((path (altodo--get-task-heading-path)))
    (when path
      (let ((last (car (last path))))
        (cons (make-string (car last) ?#) (cdr last))))))

(defun altodo--extract-task-line ()
  "Extract current task line content."
  (buffer-substring-no-properties (line-beginning-position) (line-end-position)))

(defun altodo--get-multiline-comment-region ()
  "Get region (start . end) of multiline comments following current line.
Returns nil if no multiline comments follow."
  (save-excursion
    (forward-line 1)
    (let ((start (point))
          (end nil))
      ;; Collect multiline comment lines
      (while (and (not (eobp))
                  (altodo--multiline-comment-p))
        (forward-line 1))
      (setq end (point))

      (if (> end start)
          (cons start end)
        nil))))

(defun altodo--extract-task-with-comments ()
  "Extract current task with its multiline comments.
Returns (task-line . comments-text) or (task-line . nil)."
  (let ((task-line (altodo--extract-task-line))
        (comments nil))
    (let ((region (altodo--get-multiline-comment-region)))
      (when region
        (setq comments (buffer-substring-no-properties (car region) (cdr region)))))
    (cons task-line comments)))

(defun altodo--normalize-heading-path (heading)
  "Convert HEADING into a heading path list of (LEVEL . TEXT).
HEADING may be nil, a single cons (MARKS . TEXT) where MARKS is a string
such as \"##\", or an already normalized path list of (LEVEL . TEXT)."
  (cond
   ((null heading) nil)
   ((and (consp heading) (stringp (car heading)))
    (list (cons (length (car heading)) (string-trim (cdr heading)))))
   (t heading)))

(defun altodo--find-heading-prefix-match (tree path)
  "Find the deepest node in TREE matching a prefix of PATH.
Returns (MATCHED-LEN . NODE) where MATCHED-LEN is the number of path
components matched (0 if none) and NODE is the matching heading vector or nil."
  (let ((best-len 0)
        (best-node nil)
        (plen (length path)))
    (dolist (node tree)
      (let* ((npath (aref node 6))
             (nlen (length npath)))
        (when (and (<= nlen plen)
                   (> nlen best-len)
                   (equal npath (cl-subseq path 0 nlen)))
          (setq best-len nlen
                best-node node))))
    (cons best-len best-node)))

(defun altodo--insert-done-entry-at-path (heading-path task-line comments)
  "Insert TASK-LINE and COMMENTS under HEADING-PATH in the current buffer.
HEADING-PATH is a list of (LEVEL . TEXT) from top-level to leaf, or nil.
Matches the longest existing prefix of HEADING-PATH in the buffer, creates
only missing descendant headings, and appends the entry at the end of the
leaf section."
  (let* ((path (altodo--normalize-heading-path heading-path))
         (tree (when path (altodo--collect-heading-tree)))
         (match (when path (altodo--find-heading-prefix-match tree path)))
         (matched-len (if match (car match) 0))
         (matched-node (and match (cdr match)))
         (plen (length path)))
    (cond
     ;; No heading: insert before the first heading (after YAML front matter),
     ;; or append at end of buffer when no heading exists.
     ((null path)
      (let ((first-heading (car (altodo--collect-heading-tree))))
        (if (not first-heading)
            (progn
              (goto-char (point-max))
              (unless (bolp) (insert "\n"))
              (insert task-line "\n")
              (when comments
                (insert comments)
                (unless (bolp) (insert "\n"))))
          (let* ((first-h-pos (aref first-heading 2))
                 (min-pos (or (altodo--yaml-front-matter-end-pos) (point-min)))
                 (insert-pos first-h-pos))
            (while (and (> insert-pos min-pos)
                        (save-excursion
                          (goto-char insert-pos)
                          (forward-line -1)
                          (and (>= (point) min-pos)
                               (looking-at "^[ \t]*$"))))
              (goto-char insert-pos)
              (forward-line -1)
              (setq insert-pos (point)))
            (goto-char insert-pos)
            (let ((had-blank-after (< insert-pos first-h-pos)))
              (insert task-line "\n")
              (when comments
                (insert comments)
                (unless (bolp) (insert "\n")))
              (unless had-blank-after
                (insert "\n")))))))
     ;; Full path matched: insert at end of the leaf heading's direct section.
     ((= matched-len plen)
      (goto-char (aref matched-node 5))
      (unless (bolp) (insert "\n"))
      (insert task-line "\n")
      (when comments
        (insert comments)
        (unless (bolp) (insert "\n"))))
     ;; Partial match: insert missing headings at end of matched ancestor section.
     ((> matched-len 0)
      (goto-char (aref matched-node 4))
      (unless (bolp) (insert "\n"))
      (when (> (point) (point-min)) (insert "\n"))
      (dolist (seg (cl-subseq path matched-len))
        (insert (make-string (car seg) ?#) " " (cdr seg) "\n\n"))
      (insert task-line "\n")
      (when comments
        (insert comments)
        (unless (bolp) (insert "\n"))))
     ;; No prefix matched: create full hierarchy at end of buffer.
     (t
      (goto-char (point-max))
      (unless (bolp) (insert "\n"))
      (when (> (point) (point-min)) (insert "\n"))
      (dolist (seg path)
        (insert (make-string (car seg) ?#) " " (cdr seg) "\n\n"))
      (insert task-line "\n")
      (when comments
        (insert comments)
        (unless (bolp) (insert "\n")))))))

(defun altodo--insert-done-entry (heading task-line comments)
  "Insert TASK-LINE and COMMENTS under HEADING in the current buffer.
HEADING is (LEVEL-MARKS . TEXT), a path list of (LEVEL . TEXT), or nil.
The entry goes to the end of the section of HEADING; missing headings are
created as needed."
  (altodo--insert-done-entry-at-path heading task-line comments))

(defun altodo--write-file-atomically (file)
  "Write the current buffer to FILE through a temporary file.
The temporary file is in the directory of FILE and replaces FILE by a
rename, so a failed write leaves FILE as it was."
  (let ((temp-file (make-temp-file
                    (expand-file-name ".altodo-done-"
                                      (file-name-directory file)))))
    (unwind-protect
        (progn
          (write-region (point-min) (point-max) temp-file nil 'silent)
          (set-file-modes temp-file (or (file-modes file)
                                        (default-file-modes)))
          (rename-file temp-file file t)
          (setq temp-file nil))
      (when temp-file
        (ignore-errors (delete-file temp-file))))))

(defun altodo--append-entries-to-done-file (done-file entries)
  "Append ENTRIES to DONE-FILE in a single write operation.
Each item of ENTRIES is (HEADING-PATH TASK-LINE COMMENTS).
If a buffer visits DONE-FILE, append to that buffer, and save it unless it
had unsaved changes.  Otherwise rewrite the file atomically once."
  (when entries
    (let ((visiting (find-buffer-visiting done-file)))
      (if visiting
          (with-current-buffer visiting
            (let ((was-modified (buffer-modified-p)))
              (save-excursion
                (save-restriction
                  (widen)
                  (dolist (entry entries)
                    (altodo--insert-done-entry-at-path
                     (nth 0 entry) (nth 1 entry) (nth 2 entry)))))
              (if was-modified
                  (message "altodo: appended to %s (unsaved changes, not saved)"
                           (buffer-name))
                (save-buffer))))
        (with-temp-buffer
          (when (file-exists-p done-file)
            (insert-file-contents done-file))
          (dolist (entry entries)
            (altodo--insert-done-entry-at-path
             (nth 0 entry) (nth 1 entry) (nth 2 entry)))
          (altodo--write-file-atomically done-file))))))

(defun altodo--append-to-done-file (done-file heading task-line comments)
  "Append task to DONE-FILE under HEADING with TASK-LINE and COMMENTS.
If a buffer visits DONE-FILE, append to that buffer, and save it unless it
had unsaved changes.  Otherwise rewrite the file atomically."
  (altodo--append-entries-to-done-file
   done-file (list (list heading task-line comments))))

(defun altodo--delete-task-from-buffer ()
  "Delete current task and its multiline comments from buffer."
  (let ((start (line-beginning-position))
        (end nil))
    (let ((region (altodo--get-multiline-comment-region)))
      (if region
          (setq end (cdr region))
        (setq end (line-beginning-position 2))))
    (delete-region start end)))

(defun altodo--check-can-move-tasks (done-file)
  "Signal a `user-error' unless done tasks can be moved to DONE-FILE.
The buffer must be writable, because the task is deleted from it after it
is appended to the done file.  DONE-FILE must be writable."
  (when buffer-read-only
    (user-error "Cannot move tasks: %s is read-only" (buffer-name)))
  (unless (if (file-exists-p done-file)
              (and (file-regular-p done-file) (file-writable-p done-file))
            (file-writable-p (file-name-directory done-file)))
    (user-error "Cannot write the done file: %s" done-file)))

(defcustom altodo-move-unit 'subtree
  "Unit in which done tasks are moved to the done file.
`subtree' Move a done or cancelled task with all its subtasks.  A task whose
          subtasks are not all done or cancelled is not moved.  The batch
          move and the automatic move handle only tasks without a parent.
`line'    Move only the task line and its multi-line comments.  The subtasks
          stay in the buffer, and a done subtask leaves its parent."
  :group 'altodo
  :type '(choice (const :tag "Task with subtasks" subtree)
                 (const :tag "Task line only" line)))

(defcustom altodo-move-after-days nil
  "Minimum number of days since the `#done' tag for the batch and automatic move.
If nil, every done or cancelled task is moved.  If a number N, a task is
moved only when the date of its `#done' tag is N or more days ago.  A task
without a `#done' tag that has a date is not moved.  With the unit
`subtree', every task of the subtree must be old enough.  The manual move
ignores this option."
  :group 'altodo
  :type '(choice (const :tag "Move at once" nil)
                 (natnum :tag "Days since #done")))

(defcustom altodo-move-include-cancelled-without-done nil
  "When non-nil, move cancelled tasks (`[~]') without `#done' under after-days.
When `altodo-move-after-days' is set and this option is nil (default), a
cancelled task without a parseable `#done' tag is skipped.  When non-nil,
such cancelled tasks are eligible for moving even if `altodo-move-after-days'
is set."
  :group 'altodo
  :type 'boolean)

(defun altodo--line-done-tag-value ()
  "Return the value of the `#done' tag on the current line, or nil.
Inline code spans are excluded and trailing whitespace or end of line is
required.  The quotes of a double-quoted value are removed."
  (save-excursion
    (beginning-of-line)
    (let* ((raw (buffer-substring-no-properties
                 (line-beginning-position) (line-end-position)))
           (line (altodo--mask-inline-code raw))
           (re (concat "\\(?:^\\|[ \t]\\)#done:\\("
                       altodo--done-tag-value-regex "\\)"))
           (pos 0)
           (found nil))
      (while (and (not found) (string-match re line pos))
        (let ((end (match-end 1)))
          (if (altodo--string-tag-end-ok-p line end)
              (setq found (string-trim (match-string 1 line) "\"" "\""))
            (setq pos (1+ (match-beginning 0))))))
      found)))

(defun altodo--done-tag-time (value)
  "Return the time value of the `#done' tag VALUE, or nil if not a date.
VALUE is an ISO 8601 date or timestamp (timestamps with a UTC offset such
as `Z' or `+HH:MM' are converted to the local time zone), a Unix time in
seconds, or a date in `altodo-date-format'."
  (cond
   ((string-match
     "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)\\(?:[T ]\\([0-9]\\{2\\}:[0-9]\\{2\\}\\(?::[0-9]\\{2\\}\\)?\\(?:\\.[0-9]+\\)?\\)\\(Z\\|[+-][0-9]\\{2\\}\\(?::?[0-9]\\{2\\}\\)?\\)\\)?\\'"
     value)
    (let ((year (string-to-number (match-string 1 value)))
          (month (string-to-number (match-string 2 value)))
          (day (string-to-number (match-string 3 value)))
          (tz (match-string 5 value)))
      (when (altodo--valid-date-p year month day)
        (if tz
            (condition-case nil
                (parse-iso8601-time-string value)
              (error nil))
          (altodo--encode-date year month day)))))
   ((string-match
     "\\`\\([0-9]\\{4\\}\\)-\\([0-9]\\{2\\}\\)-\\([0-9]\\{2\\}\\)[T ][0-9]\\{2\\}:[0-9]\\{2\\}"
     value)
    (let ((year (string-to-number (match-string 1 value)))
          (month (string-to-number (match-string 2 value)))
          (day (string-to-number (match-string 3 value))))
      (when (altodo--valid-date-p year month day)
        (altodo--encode-date year month day))))
   ((string-match-p "\\`[0-9]\\{9,\\}\\'" value)
    (seconds-to-time (string-to-number value)))
   (t (altodo--parse-date value))))

(defun altodo--done-tag-days-ago ()
  "Return the days from the `#done' tag on the current line to today.
Return nil if the line has no `#done' tag with a date."
  (let* ((value (altodo--line-done-tag-value))
         (time (and value (altodo--done-tag-time value))))
    (and time (round (- (altodo--days-diff time))))))

(defun altodo--old-enough-to-move-p (end)
  "Return non-nil if the done tasks from point to END are old enough to move.
Always true if `altodo-move-after-days' is nil.  With the unit `subtree'
every task up to END must be old enough, otherwise only the task at point."
  (or (null altodo-move-after-days)
      (save-excursion
        (let ((old-enough t)
              (limit (if (eq altodo-move-unit 'subtree)
                         end
                       (line-beginning-position 2))))
          (while (and old-enough (< (point) limit))
            (when (altodo--task-p)
              (let ((days (altodo--done-tag-days-ago)))
                (unless (or (and days (>= days altodo-move-after-days))
                            (and altodo-move-include-cancelled-without-done
                                 (null days)
                                 (altodo--line-cancelled-p)))
                  (setq old-enough nil))))
            (forward-line 1))
          old-enough))))

(defun altodo--task-subtree-end ()
  "Return the end position of the subtree of the task at point.
The subtree is the task line and the following lines that are indented
deeper than it: subtasks, `///' lines and multi-line comments (including
fenced code blocks inside multi-line comments).  A blank line outside a
comment fence belongs to the subtree only if a task or `///' line that is
indented deeper follows it.  The end is the beginning of the line after
the subtree."
  (save-excursion
    (let ((indent (altodo--leading-spaces))
          (end (line-beginning-position 2))
          (inside t))
      (forward-line 1)
      (while (and inside (not (eobp)))
        (let ((fstate (altodo--line-fence-state)))
          (cond
           ((and (integerp fstate) (> fstate indent))
            (setq end (line-beginning-position 2))
            (forward-line 1))
           ((looking-at "^$")
            (while (and (not (eobp)) (looking-at "^$"))
              (forward-line 1))
            (unless (and (not (eobp))
                         (> (altodo--leading-spaces) indent)
                         (altodo--task-or-comment-line-p))
              (setq inside nil)))
           ((<= (altodo--leading-spaces) indent)
            (setq inside nil))
           (t
            (setq end (line-beginning-position 2))
            (forward-line 1)))))
      end)))

(defun altodo--subtree-completed-p (end)
  "Return non-nil if all tasks from point to END are done or cancelled."
  (save-excursion
    (let ((completed t))
      (while (and completed (< (point) end))
        (when (and (altodo--task-p)
                   (not (altodo--is-done-or-cancelled-task)))
          (setq completed nil))
        (forward-line 1))
      completed)))

(defun altodo--count-tasks (end)
  "Return the number of task lines from point to END."
  (save-excursion
    (let ((count 0))
      (while (< (point) end)
        (when (altodo--task-p)
          (setq count (1+ count)))
        (forward-line 1))
      count)))

(defun altodo--task-has-parent-p ()
  "Return non-nil if the task at point is a subtask of another task."
  (save-excursion
    (let ((indent (altodo--leading-spaces))
          (found nil)
          (parent nil))
      (when (> indent 0)
        (while (and (not found) (not (bobp)))
          (forward-line -1)
          (unless (looking-at "^$")
            (when (< (altodo--leading-spaces) indent)
              (setq found t
                    parent (altodo--task-p))))))
      parent)))

(defun altodo--indented-subtree-text (start end indent)
  "Return the text from START to END without the first INDENT spaces of a line."
  (let ((text (buffer-substring-no-properties start end)))
    (if (zerop indent)
        text
      (let ((pattern (format "^ \\{1,%d\\}" indent)))
        (mapconcat (lambda (line) (replace-regexp-in-string pattern "" line))
                   (split-string text "\n") "\n")))))

(defun altodo--extract-move-entry (unit heading-tree)
  "Extract the movable task entry at point in UNIT using HEADING-TREE.
Returns (HEADING-PATH TASK-LINE COMMENTS START END COUNT)."
  (let ((heading-path (altodo--get-task-heading-path heading-tree)))
    (if (eq unit 'subtree)
        (let* ((start (line-beginning-position))
               (end (altodo--task-subtree-end))
               (indent (altodo--leading-spaces))
               (count (altodo--count-tasks end))
               (text (altodo--indented-subtree-text start end indent))
               (newline (string-search "\n" text))
               (task-line (substring text 0 newline))
               (rest (and newline (substring text (1+ newline))))
               (comments (and rest (not (string-empty-p rest)) rest)))
          (list heading-path task-line comments start end count))
      (let* ((start (line-beginning-position))
             (region (altodo--get-multiline-comment-region))
             (end (if region (cdr region) (line-beginning-position 2)))
             (task-data (altodo--extract-task-with-comments)))
        (list heading-path (car task-data) (cdr task-data) start end 1)))))

(defun altodo--move-task-to-done-file (unit)
  "Move the task at point to the done file in UNIT, `subtree' or `line'.
Signal a `user-error' if the task is not done or cancelled, if UNIT is
`subtree' and a subtask is not done, or if the move is not possible.
Return the number of tasks moved."
  (unless (buffer-file-name)
    (user-error "Buffer is not visiting a file"))
  (unless (altodo--is-done-or-cancelled-task)
    (user-error "Current line is not a done or cancelled task"))
  (let ((done-file (altodo--get-done-file-path)))
    (altodo--check-can-move-tasks done-file)
    (when (eq unit 'subtree)
      (unless (altodo--subtree-completed-p (altodo--task-subtree-end))
        (user-error "Cannot move: the task has subtasks that are not done")))
    (let* ((entry (altodo--extract-move-entry unit nil))
           (heading-path (nth 0 entry))
           (task-line (nth 1 entry))
           (comments (nth 2 entry))
           (start (nth 3 entry))
           (end (nth 4 entry))
           (count (nth 5 entry)))
      (altodo--append-to-done-file done-file heading-path task-line comments)
      (delete-region start end)
      (if (eq unit 'subtree)
          (message "Moved %d task(s) to %s" count done-file)
        (message "Moved task to %s" done-file))
      count)))

(defun altodo-move-done-tasks-at-point ()
  "Move the done or cancelled task at point to the done file.
The unit is set by `altodo-move-unit'."
  (interactive)
  (altodo--move-task-to-done-file altodo-move-unit)
  nil)

(defun altodo-move-done-task-alone ()
  "Move only the done or cancelled task line at point to the done file.
Its subtasks stay in the buffer, whatever `altodo-move-unit' is."
  (interactive)
  (altodo--move-task-to-done-file 'line)
  nil)

(defun altodo--movable-in-batch-p ()
  "Return non-nil if the done task at point is moved by the batch move.
With `altodo-move-unit' `subtree', that is a task without a parent whose
subtasks are all done or cancelled.  If `altodo-move-after-days' is set, the
`#done' dates must also be old enough."
  (and (if (eq altodo-move-unit 'line)
           t
         (and (not (altodo--task-has-parent-p))
              (save-excursion
                (altodo--subtree-completed-p (altodo--task-subtree-end)))))
       (altodo--old-enough-to-move-p (altodo--task-subtree-end))))

(defun altodo-move-all-done-tasks (&optional auto-save)
  "Move all done/cancelled tasks in buffer to done file.
The unit is set by `altodo-move-unit'.  All movable entries are collected
first and written to the done file in a single atomic operation.
If AUTO-SAVE is non-nil, save buffer after moving tasks."
  (interactive)
  (unless (buffer-file-name)
    (user-error "Buffer is not visiting a file"))
  (let* ((done-file (altodo--get-done-file-path))
         (heading-tree (altodo--collect-heading-tree))
         (collected nil)
         (count 0)
         (original-pos (point)))
    (goto-char (point-min))
    (while (not (eobp))
      (if (and (altodo--is-done-or-cancelled-task)
               (altodo--movable-in-batch-p))
          (let ((entry (altodo--extract-move-entry altodo-move-unit heading-tree)))
            (push entry collected)
            (setq count (+ count (nth 5 entry)))
            (goto-char (nth 4 entry)))
        (forward-line 1)))
    (when collected
      (altodo--check-can-move-tasks done-file)
      (let ((ordered (nreverse collected)))
        (altodo--append-entries-to-done-file
         done-file
         (mapcar (lambda (e) (list (nth 0 e) (nth 1 e) (nth 2 e))) ordered))
        ;; Delete from bottom to top so earlier positions remain valid.
        (dolist (e (reverse ordered))
          (delete-region (nth 3 e) (nth 4 e)))))
    (when (and auto-save (buffer-modified-p))
      (save-buffer))
    (goto-char (min original-pos (point-max)))
    (message "Moved %d task(s) to done file" count)))


;;; Date Input

(defvar-local altodo--calendar-target nil
  "In the calendar buffer: (MARKER . KIND) of the line to set the date on.
KIND is `due' or `start'.")

(defun altodo--format-date-list (date)
  "Return DATE, a list (MONTH DAY YEAR), as a string in `altodo-date-format'."
  (format-time-string (or altodo-date-format "%Y-%m-%d")
                      (encode-time (list 0 0 12 (nth 1 date) (nth 0 date)
                                         (nth 2 date) nil -1 nil))))

(defun altodo--line-date-bounds (kind)
  "Return (START . END) of the date text of KIND on the current line, or nil.
KIND is `due' (the date after \"->\") or `start' (the date before it)."
  (save-excursion
    (beginning-of-line)
    (when (re-search-forward
           (if (eq kind 'due)
               (altodo--due-date-regex)
             (altodo--start-date-regex))
           (line-end-position) t)
      (cons (match-beginning 1) (match-end 1)))))

(defun altodo--current-line-date (kind)
  "Return the date of KIND on the current line as (MONTH DAY YEAR), or nil."
  (let ((value (if (eq kind 'due)
                   (altodo--line-due-date-value)
                 (altodo--line-start-date-value))))
    (when (and value (string-match "\\`\\([0-9]+\\)-\\([0-9]+\\)-\\([0-9]+\\)\\'" value))
      (list (string-to-number (match-string 2 value))
            (string-to-number (match-string 3 value))
            (string-to-number (match-string 1 value))))))

(defun altodo--set-line-date (kind date)
  "Set the date of KIND on the current line to DATE, a list (MONTH DAY YEAR).
KIND is `due' or `start'.  An existing date of KIND is replaced.  Otherwise
the date is added: a due date as \"-> DATE\", a start date as \"DATE ->\";
if the other date exists, the arrow is shared (\"START -> DUE\")."
  (unless (or (altodo--task-p) (altodo--comment-p))
    (user-error "Not on a task or comment line"))
  (let ((text (altodo--format-date-list date))
        (bounds (altodo--line-date-bounds kind)))
    (save-excursion
      (cond
       (bounds
        (goto-char (car bounds))
        (delete-region (car bounds) (cdr bounds))
        (insert text))
       ((eq kind 'due)
        (let ((start-bounds (altodo--line-date-bounds 'start)))
          (if start-bounds
              (progn (goto-char (+ (cdr start-bounds) 3))
                     (insert " " text))
            (end-of-line)
            (insert " -> " text))))
       (t
        (let ((due-bounds (altodo--line-date-bounds 'due)))
          (if due-bounds
              (progn (goto-char (- (car due-bounds) 3))
                     (insert text " "))
            (end-of-line)
            (insert " " text " ->"))))))))

(defun altodo--select-date-with-calendar (kind)
  "Open the calendar and set the date of KIND on the current line from it.
Move to a date and press RET; press q to cancel."
  (unless (or (altodo--task-p) (altodo--comment-p))
    (user-error "Not on a task or comment line"))
  (let ((marker (point-marker))
        (initial (or (altodo--current-line-date kind) (calendar-current-date))))
    (calendar)
    (with-current-buffer calendar-buffer
      (setq-local calendar-week-start-day altodo-week-start-day)
      (setq altodo--calendar-target (cons marker kind))
      (use-local-map
       (make-composed-keymap
        (let ((map (make-sparse-keymap)))
          (define-key map (kbd "RET") #'altodo-calendar-pick-date)
          map)
        calendar-mode-map))
      (calendar-redraw)
      (calendar-goto-date initial))
    (message "Move to a date and press RET to set the %s date (q: cancel)"
             kind)))

(defun altodo-calendar-pick-date ()
  "Set the date at the cursor on the task line that opened the calendar."
  (interactive)
  (unless altodo--calendar-target
    (user-error "This calendar was not opened by altodo"))
  (let ((date (calendar-cursor-to-date))
        (marker (car altodo--calendar-target))
        (kind (cdr altodo--calendar-target)))
    (unless date
      (user-error "Move the cursor to a date"))
    (with-current-buffer (marker-buffer marker)
      (save-excursion
        (goto-char marker)
        (altodo--set-line-date kind date)))
    (calendar-exit)
    (message "Set the %s date to %s" kind (altodo--format-date-list date))))

(defun altodo--input-date-in-minibuffer (kind)
  "Read a date in the minibuffer and set the date of KIND on the current line."
  (unless (or (altodo--task-p) (altodo--comment-p))
    (user-error "Not on a task or comment line"))
  (altodo--set-line-date
   kind (calendar-read-date nil (or (altodo--current-line-date kind)
                                    (calendar-current-date)))))

(defun altodo-select-due-calendar ()
  "Select the due date (-> DATE) of the task at point in a calendar window.
Move to a date and press RET; press q to cancel."
  (interactive)
  (altodo--select-date-with-calendar 'due))

(defun altodo-select-start-calendar ()
  "Select the start date (DATE ->) of the task at point in a calendar window.
Move to a date and press RET; press q to cancel."
  (interactive)
  (altodo--select-date-with-calendar 'start))

(defun altodo-input-due-date ()
  "Input the due date (-> DATE) of the task at point in the minibuffer."
  (interactive)
  (altodo--input-date-in-minibuffer 'due))

(defun altodo-input-start-date ()
  "Input the start date (DATE ->) of the task at point in the minibuffer."
  (interactive)
  (altodo--input-date-in-minibuffer 'start))


;;; Filter Functions

(defun altodo--filter-init ()
  "Initialize filter system."
  (add-to-invisibility-spec 'altodo-filter))


(defun altodo-filter-clear ()
  "Clear all filters.
In the sidebar, clear the filters of its altodo buffer."
  (interactive)
  (let ((source (bound-and-true-p altodo-sidebar--source-buffer)))
    (if (and source (buffer-live-p source))
        (with-current-buffer source
          (altodo-filter-clear))
      (mapc #'delete-overlay altodo--filter-overlays)
      (setq altodo--filter-overlays nil)
      (setq altodo--filter-mode nil)
      (altodo-sidebar--reset-selection)
      (message "Filter cleared"))))


;; The commands below apply a DSL pattern (see `altodo--compile-simple-pattern')
;; to the buffer, so that the commands, the sidebar and the patterns of
;; `.altodo-locals.el' have one meaning for "done", "overdue" and so on.

(defvar altodo-filter-pattern-history nil
  "History of the DSL patterns read by `altodo-filter-by-pattern'.")

(defun altodo--apply-dsl-filter (pattern mode)
  "Show only the lines that match the DSL PATTERN and remember MODE.
MODE is the symbol stored in `altodo--filter-mode'.  An invalid PATTERN
signals a `user-error' and changes nothing."
  (let ((predicate
         (condition-case err
             (let ((normalized (altodo--normalize-pattern pattern)))
               (unless (altodo--validate-pattern normalized)
                 (error "Invalid pattern structure: %S" normalized))
               (altodo--compile-normalized-pattern normalized))
           (error (user-error "Invalid DSL pattern \"%s\": %s" pattern
                              (error-message-string err))))))
    (altodo--filter-lines predicate)
    (setq altodo--filter-mode mode)
    (altodo-sidebar--reset-selection)))

(defun altodo-filter-by-pattern (pattern)
  "Show only the lines that match the DSL PATTERN.
PATTERN is written as in the `:pattern' of a sidebar entry, for example
\"and:open,due-date:overdue\".  See `altodo-debug-explain-pattern' to find
out why a pattern does not match what you expect."
  (interactive
   (list (read-string "DSL pattern: " nil 'altodo-filter-pattern-history)))
  (altodo--apply-dsl-filter pattern (intern (format "pattern:%s" pattern))))

(defun altodo-filter-show-done-only ()
  "Show only done tasks."
  (interactive)
  (altodo--apply-dsl-filter "done" 'done))

(defun altodo-filter-show-progress-only ()
  "Show only tasks in progress."
  (interactive)
  (altodo--apply-dsl-filter "progress" 'progress))

(defun altodo-filter-show-waiting-only ()
  "Show only waiting tasks."
  (interactive)
  (altodo--apply-dsl-filter "waiting" 'waiting))

(defun altodo-filter-show-open-only ()
  "Show only open tasks."
  (interactive)
  (altodo--apply-dsl-filter "open" 'open))

(defun altodo-filter-show-cancelled-only ()
  "Show only cancelled tasks."
  (interactive)
  (altodo--apply-dsl-filter "cancelled" 'cancelled))

(defun altodo-filter-show-priority ()
  "Show only tasks with priority flag."
  (interactive)
  (altodo--apply-dsl-filter "priority" 'priority))

(defun altodo-filter-show-star ()
  "Show only tasks with star flag."
  (interactive)
  (altodo--apply-dsl-filter "star" 'star))

(defun altodo-filter-show-tag (tag)
  "Show only tasks with TAG."
  (interactive "sTag: ")
  (altodo--apply-dsl-filter (format "tag:%s" tag) (intern (format "tag:%s" tag)))
  (message "Showing tasks with tag #%s" tag))

(defun altodo-filter-show-overdue ()
  "Show only the unfinished tasks whose due date has passed."
  (interactive)
  (altodo--apply-dsl-filter
   "and:task,due-date:overdue,not:state-any:done|cancelled" 'overdue)
  (message "Showing overdue tasks only"))

(defun altodo-filter-show-person (person)
  "Show only tasks with PERSON."
  (interactive "sPerson: ")
  (altodo--apply-dsl-filter (format "person:%s" person)
                            (intern (format "person:%s" person)))
  (message "Showing tasks with person @%s" person))


;;; Sidebar UI

;; Customization Variables

(defvar altodo-sidebar--buffer-alist nil
  "Alist mapping source-buffer to sidebar-buffer.")

(defcustom altodo-sidebar-position 'left
  "Position of sidebar window.
Either \\='left, \\='right, \\='above or \\='below.
Can be overridden by .altodo-locals.el."
  :group 'altodo
  :type '(choice (const left) (const right) (const above) (const below)))

(defcustom altodo-sidebar-size 0.2
  "Size of sidebar window.
Either a positive integer (rows/columns) or a percentage (0 < size < 1).
Can be overridden by .altodo-locals.el."
  :group 'altodo
  :type 'number)

(defcustom altodo-sidebar-indent 2
  "Number of spaces for each nesting level.
Can be overridden by .altodo-locals.el."
  :group 'altodo
  :type 'integer)

(defcustom altodo-sidebar-focus-after-activation nil
  "Whether to move the focus to the source window after a filter is applied.
Selecting a filter entry of the sidebar applies it to the source buffer.
When this is non-nil, the source window is selected afterward; otherwise the
sidebar keeps the focus."
  :group 'altodo
  :type 'boolean)

(defcustom altodo-sidebar-hide-mode-line nil
  "Whether to hide mode-line in sidebar."
  :group 'altodo
  :type 'boolean)

(defcustom altodo-sidebar-hide-line-numbers t
  "Whether to hide line numbers in sidebar."
  :group 'altodo
  :type 'boolean)

(defcustom altodo-default-filter-patterns
  '((:title "" :type calendar :nest 1)
    (:title "Status" :type group-header :nest 0)
    (:title "Open [ ] - %n" :type search-simple :pattern "open" :count-format t :nest 1)
    (:title "In Progress [@] - %n" :type search-simple :pattern "progress" :count-format t :nest 1)
    (:title "Waiting [w] - %n" :type search-simple :pattern "waiting" :count-format t :nest 1)
    (:title "Done [x] - %n" :type search-simple :pattern "done" :count-format t :nest 1)
    (:title "Cancelled [~] - %n" :type search-simple :pattern "cancelled" :count-format t :nest 1)

    (:title "Flags" :type group-header :nest 0)
    (:title "Priority (!) - %n" :type search-simple :pattern "priority" :count-format t :nest 1)
    (:title "Star (+) - %n" :type search-simple :pattern "star" :count-format t :nest 1)
    (:title "Due" :type group-header :nest 0)
    (:title "Open and Over Due - %n"
            :type search-simple
            :pattern "and:due-date:overdue,not:state-any:done|cancelled"
            :count-format t :nest 1
            :face altodo-sidebar-search-lambda-face
            :face-rules ((>= 1 error)))
    (:title "Open and Due Today - %n"
            :type search-simple
            :pattern "and:due-date:today,not:state-any:done|cancelled"
            :count-format t :nest 1
            :face altodo-sidebar-search-lambda-face
            :face-rules ((>= 1 error)))
    (:title "Open and Due This Week - %n"
            :type search-simple
            :pattern "and:due-date:this-week,not:due-date:today,not:state-any:done|cancelled"
            :count-format t :nest 1
            :face altodo-sidebar-search-lambda-face)
    (:title "Tags" :type group-header :nest 0)
    (:title "#%s - %n" :type dynamic :dynamic-type "tag" :count-format t :limit 5 :nest 1
            :exclude-tag ("id" "dep" "done") :tag-mode "name-only")

    (:title "People" :type group-header :nest 0)
    (:title "@%s - %n" :type dynamic :dynamic-type "person" :count-format t :limit 5 :nest 1)

    (:title "Headings" :type group-header :nest 0)
    (:title "%s - %n" :type dynamic :dynamic-type "heading" :count-format t :nest 1)

    (:title "Section" :type separator :pattern "─" :nest 0)
    (:title "[Clear Filter]" :type command :nest 0 :command altodo-filter-clear))
  "Default filter patterns for sidebar when .altodo-locals.el is not found.
Each entry is a plist with properties like :title, :type, :pattern, etc.
See `doc/design-filter.md` for detailed specification."
  :type '(repeat plist)
  :group 'altodo)

(defvar-local altodo-sidebar--source-buffer nil
  "The altodo buffer that this sidebar is associated with.")

;; The selection state is the four variables below.  Change them only with
;; `altodo-sidebar--set-selection'.
(defvar-local altodo-sidebar--selected-filters nil
  "List of the selected filter entries of the sidebar.
Each element is an entry plist from altodo-filter-patterns.  It has one
element after a click on an entry (mode `single') and the entries chosen
with \\[altodo-sidebar-toggle-selection] in mode `multiple'.")

(defvar-local altodo-sidebar--combine-mode 'and
  "Combine mode for multiple filters: \\='and or \\='or.
Default: \\='and (more restrictive).")

(defvar-local altodo-sidebar--selection-mode nil
  "Current selection mode: \\='single, \\='multiple, or nil (no selection).")

(defvar-local altodo-sidebar--current-combined-predicate nil
  "Current combined predicate for multiple filter selection.
Set by altodo-sidebar--apply-combined-filter.
Used by altodo-sidebar--render for dynamic count calculation.")

(defun altodo-sidebar--set-selection (entries mode &optional predicate)
  "Set the selection of the sidebar of the current buffer.
ENTRIES are the selected filter entries, MODE is `single', `multiple' or nil,
and PREDICATE is the combined predicate of ENTRIES in mode `multiple'.
This is the only function that changes the three variables, so they do not
disagree.  Nothing happens when the buffer has no sidebar."
  (altodo--with-sidebar-buffer
   (lambda ()
     (setq altodo-sidebar--selected-filters entries
           altodo-sidebar--selection-mode mode
           altodo-sidebar--current-combined-predicate predicate))))

(defun altodo-sidebar--reset-selection ()
  "Clear the selection of the sidebar of the current buffer and redraw it.
Nothing happens when the buffer has no sidebar."
  (when (altodo--get-sidebar-buffer)
    (altodo-sidebar--set-selection nil nil)
    (altodo-sidebar-refresh)
    (altodo--update-sidebar-modeline)))

(defun altodo-sidebar--multiple-p ()
  "Return non-nil if the current sidebar buffer has a multiple selection."
  (and altodo-sidebar--selected-filters
       (not (eq altodo-sidebar--selection-mode 'single))))

(defun altodo-sidebar--entry-state (entry)
  "Return `selected', `active' or nil for the filter ENTRY.
The current buffer is the sidebar.  ENTRY is `active' when it was clicked
and `selected' when it is one of several entries chosen with s."
  (when (member entry altodo-sidebar--selected-filters)
    (if (eq altodo-sidebar--selection-mode 'single) 'active 'selected)))

;; Generic Sidebar Framework Functions

(defun altodo-sidebar--display (config)
  "Display sidebar with CONFIG.
CONFIG is a plist with :name, :position, :width, :dedicated, :entries.
Returns the displayed window."
  (let ((buf (get-buffer-create (plist-get config :name))))
    (altodo-sidebar--setup-buffer buf config)
    (let ((action (altodo-sidebar--make-display-action config)))
      (let ((win (display-buffer buf action)))
        ;; Render after window is displayed
        (altodo-sidebar--render buf config)
        win))))

;;; Sidebar Calendar and Agenda

(defcustom altodo-calendar-heavy-count 3
  "Number of due tasks on one day from which the calendar uses the heavy face."
  :group 'altodo-calendar
  :type 'natnum)

(defcustom altodo-calendar-priority 'due
  "Which date wins on a day that has both due and start dates.
It decides the face of the day in the sidebar calendar and the filter that
a click on the day applies: the tasks due that day, or the tasks that start
that day."
  :group 'altodo-calendar
  :type '(choice (const :tag "Due date" due)
                 (const :tag "Start date" start)))

(defface altodo-agenda-date-face
  '((t :inherit default))
  "Face for the date of a line of the sidebar agenda."
  :group 'altodo-calendar)

(defface altodo-agenda-today-face
  '((t :inherit default :weight bold))
  "Face for today in the sidebar agenda."
  :group 'altodo-calendar)

(defface altodo-agenda-overdue-face
  '((t :inherit (altodo-calendar-overdue-face error)))
  "Face for the overdue line of the sidebar agenda."
  :group 'altodo-calendar)

(defface altodo-agenda-empty-face
  '((t :inherit shadow))
  "Face for a day without tasks in the sidebar agenda."
  :group 'altodo-calendar)

(defface altodo-agenda-count-face
  '((t :weight bold))
  "Face for the counts in the sidebar agenda."
  :group 'altodo-calendar)

(defvar-local altodo-sidebar--calendar-month nil
  "Month shown by the sidebar calendar as (MONTH . YEAR), or nil for this month.")

(defun altodo--today-date-list ()
  "Return today as a list (MONTH DAY YEAR)."
  (let ((decoded (decode-time (altodo--today-start))))
    (list (nth 4 decoded) (nth 3 decoded) (nth 5 decoded))))

(defun altodo--date-key (date)
  "Return DATE, a list (MONTH DAY YEAR), as the string YYYY-MM-DD."
  (format "%04d-%02d-%02d" (nth 2 date) (nth 0 date) (nth 1 date)))

(defun altodo--normalized-date-key (value)
  "Return VALUE, a string YYYY-MM-DD, padded, or nil if it is not a real date."
  (when (and value
             (string-match "\\`\\([0-9]+\\)-\\([0-9]+\\)-\\([0-9]+\\)\\'" value))
    (let ((year (string-to-number (match-string 1 value)))
          (month (string-to-number (match-string 2 value)))
          (day (string-to-number (match-string 3 value))))
      (when (altodo--valid-date-p year month day)
        (format "%04d-%02d-%02d" year month day)))))

(defun altodo--collect-date-counts (source-buffer count-done)
  "Count the tasks per due date and start date in SOURCE-BUFFER.
Return a hash table from YYYY-MM-DD to (DUE . START).  Tasks that are done
or cancelled are counted only if COUNT-DONE is non-nil."
  (let ((table (make-hash-table :test 'equal)))
    (when (and source-buffer (buffer-live-p source-buffer))
      (with-current-buffer source-buffer
        (save-excursion
          (goto-char (point-min))
          (while (not (eobp))
            (when (and (altodo--task-p)
                       (or count-done
                           (not (altodo--is-done-or-cancelled-task))))
              (let ((due (altodo--normalized-date-key
                          (altodo--line-due-date-value)))
                    (start (altodo--normalized-date-key
                            (altodo--line-start-date-value))))
                (when due
                  (let ((entry (gethash due table (cons 0 0))))
                    (puthash due (cons (1+ (car entry)) (cdr entry)) table)))
                (when start
                  (let ((entry (gethash start table (cons 0 0))))
                    (puthash start (cons (car entry) (1+ (cdr entry))) table)))))
            (forward-line 1)))))
    table))

(defun altodo--overdue-count (counts today-key)
  "Return the number of due tasks before TODAY-KEY in the hash table COUNTS."
  (let ((total 0))
    (maphash (lambda (key value)
               (when (string< key today-key)
                 (setq total (+ total (car value)))))
             counts)
    total))

(defun altodo--day-kind (info target)
  "Return `due', `start' or nil: the kind of date that decides a day.
INFO is the cons (DUE . START) of the counts of the day, or nil.  TARGET is
`due', `start' or `both'.  A day with both kinds takes the kind of
`altodo-calendar-priority'."
  (let ((due (and info (memq target '(due both)) (> (car info) 0)))
        (start (and info (memq target '(start both)) (> (cdr info) 0))))
    (cond ((and due start) altodo-calendar-priority)
          (due 'due)
          (start 'start))))

(defun altodo--day-filter-entry (date kind)
  "Return the sidebar filter entry for the tasks of DATE.
DATE is a list (MONTH DAY YEAR).  KIND is `due' or `start'."
  (let ((text (altodo--format-date-list date)))
    (list :title (format "%s %s" (altodo--date-key date) kind)
          :type 'search-simple
          :pattern (format "%s-date:%s" kind text))))

(defun altodo--calendar-selection-p (entry _config _source-buffer)
  "Return non-nil if the filter ENTRY is selected or active in the sidebar.
CONFIG is the sidebar configuration and SOURCE-BUFFER the altodo buffer."
  (altodo-sidebar--entry-state entry))

(defun altodo--calendar-day-info (date counts target today-key config source-buffer)
  "Return the day information of DATE for `altodo-calendar-insert'.
COUNTS is the hash table of `altodo--collect-date-counts'.  TARGET is
`due', `start' or `both'.  TODAY-KEY is the key of today.  CONFIG is the
sidebar configuration and SOURCE-BUFFER the altodo buffer.  Only a day that
has tasks of the target kind is a button."
  (let* ((key (altodo--date-key date))
         (info (gethash key counts))
         (kind (altodo--day-kind info target)))
    (when kind
      (let* ((entry (altodo--day-filter-entry date kind))
             (selected (altodo--calendar-selection-p entry config source-buffer)))
        (list :faces
              (delq nil
                    (list (and selected 'altodo-calendar-selected-face)
                          (and (eq kind 'due) (string< key today-key)
                               'altodo-calendar-overdue-face)
                          (if (eq kind 'due)
                              (if (>= (car info) altodo-calendar-heavy-count)
                                  'altodo-calendar-due-heavy-face
                                'altodo-calendar-due-face)
                            'altodo-calendar-start-face)))
              :action #'altodo-sidebar--apply-filter
              :properties (list 'sidebar-entry entry)
              :help (format "%d due, %d start" (car info) (cdr info)))))))

(defun altodo-sidebar--insert-calendar (entry config source-buffer sidebar-window)
  "Insert the month calendar of the sidebar ENTRY (type `calendar').
CONFIG is the sidebar configuration, SOURCE-BUFFER the altodo buffer and
SIDEBAR-WINDOW the window of the sidebar or nil.  The calendar is drawn by
`altodo-calendar-insert'.  Days that have tasks are buttons that filter the
tasks of the day.  The entry accepts the properties `:count-done' and
`:calendar-target' (`due', `start' or `both', the default)."
  (let* ((indent-width (* (or (plist-get entry :nest) 0) (plist-get config :indent)))
         (indent (make-string indent-width ?\s))
         (target (or (plist-get entry :calendar-target) 'both))
         (counts (altodo--collect-date-counts source-buffer
                                              (plist-get entry :count-done)))
         (today (altodo--today-date-list))
         (today-key (altodo--date-key today))
         (shown (or altodo-sidebar--calendar-month
                    (cons (nth 0 today) (nth 2 today))))
         (title (plist-get entry :title)))
    (when (and title (not (string-empty-p title)))
      (insert indent (propertize title 'face 'altodo-sidebar-group-header-face
                                 'read-only t)
              "\n"))
    (if (and sidebar-window (< (window-body-width sidebar-window)
                               (+ indent-width (altodo-calendar-width))))
        (insert indent (propertize "(sidebar is too narrow for the calendar)"
                                   'face 'altodo-agenda-empty-face 'read-only t)
                "\n")
      (altodo-calendar-insert
       (car shown) (cdr shown)
       :indent indent-width
       :week-start altodo-week-start-day
       :today today
       :nav-function #'altodo-sidebar--calendar-move
       :day-function (lambda (date)
                       (altodo--calendar-day-info date counts target today-key
                                                  config source-buffer))))))

(defun altodo--agenda-setting (entry property default)
  "Return the PROPERTY of the sidebar ENTRY, or DEFAULT if it has none."
  (if (plist-member entry property)
      (plist-get entry property)
    default))

(defun altodo--agenda-weekday-name (weekday)
  "Return the name of WEEKDAY (0 is Sunday) for the agenda.
When `altodo-calendar-day-names' is changed from its default, use it, so
that the agenda and the calendar show the same names.  Otherwise use the
abbreviation of the language of Emacs, such as \"Tue\"."
  (if (equal altodo-calendar-day-names altodo-calendar-default-day-names)
      (aref calendar-day-abbrev-array weekday)
    (aref altodo-calendar-day-names weekday)))

(defun altodo--agenda-format-date (date format)
  "Return DATE, a list (MONTH DAY YEAR), as a string in FORMAT.
FORMAT is `altodo' (the format `altodo-date-format'), `done-tag' (the format
`altodo-done-tag-datetime-format') or a string for `format-time-string'."
  (format-time-string
   (pcase format
     ('altodo (or altodo-date-format "%Y-%m-%d"))
     ('done-tag (or altodo-done-tag-datetime-format "%Y-%m-%d"))
     ((pred stringp) format)
     (_ "%Y-%m-%d"))
   (encode-time (list 0 0 12 (nth 1 date) (nth 0 date) (nth 2 date) nil -1 nil))))

(defun altodo--pad-right (text width)
  "Return TEXT padded with spaces on the right to WIDTH display columns."
  (concat text (make-string (max 0 (- width (string-width text))) ?\s)))

(defun altodo-sidebar--insert-agenda (entry config source-buffer _sidebar-window)
  "Insert the agenda of the sidebar ENTRY (type `agenda').
The agenda has one line per day from today, with the numbers of the due (D)
and start (S) dates.  CONFIG is the sidebar configuration and SOURCE-BUFFER
the altodo buffer.  The entry accepts `:days' (default 7), `:count-done',
`:agenda-overdue' and `:calendar-target' (`due', `start' or `both', the
default).  By default a line with the overdue tasks is shown; a nil
`:agenda-overdue' hides it.  The display is set with the properties of the
entry: `:date-format' (`altodo', the default, follows `altodo-date-format';
`done-tag' follows `altodo-done-tag-datetime-format'; a string is an own
format for `format-time-string'), `:show-weekday' (default t),
`:today-label' (\"Today\"), `:tomorrow-label' (\"Tomorrow\"),
`:overdue-label' (\"Overdue\") and `:label-newline' (nil; non-nil puts a
label on a line of its own)."
  (let* ((indent-width (* (or (plist-get entry :nest) 0) (plist-get config :indent)))
         (indent (make-string indent-width ?\s))
         (target (or (plist-get entry :calendar-target) 'both))
         (days (or (plist-get entry :days) 7))
         (date-format (altodo--agenda-setting entry :date-format 'altodo))
         (show-weekday (altodo--agenda-setting entry :show-weekday t))
         (today-label (altodo--agenda-setting entry :today-label "Today"))
         (tomorrow-label (altodo--agenda-setting entry :tomorrow-label "Tomorrow"))
         (overdue-label (altodo--agenda-setting entry :overdue-label "Overdue"))
         (newline (altodo--agenda-setting entry :label-newline nil))
         (show-overdue (and (> (altodo--overdue-count
                                (altodo--collect-date-counts
                                 source-buffer (plist-get entry :count-done))
                                (altodo--date-key (altodo--today-date-list)))
                               0)
                            (not (and (plist-member entry :agenda-overdue)
                                      (null (plist-get entry :agenda-overdue))))
                            (memq target '(due both))))
         ;; The column of the labels, when they share a line with the date.
         (label-width (if newline
                          0
                        (apply #'max (mapcar #'string-width
                                             (append (list today-label
                                                           tomorrow-label)
                                                     (and show-overdue
                                                          (list overdue-label)))))))
         ;; A line under a label is indented.
         (detail-indent (if newline (concat indent "  ") indent))
         (counts (altodo--collect-date-counts source-buffer
                                              (plist-get entry :count-done)))
         (today (altodo--today-date-list))
         (today-key (altodo--date-key today))
         (today-absolute (calendar-absolute-from-gregorian today))
         (title (plist-get entry :title))
         (overdue (altodo--overdue-count counts today-key)))
    (when (and title (not (string-empty-p title)))
      (insert indent (propertize title 'face 'altodo-sidebar-group-header-face
                                 'read-only t)
              "\n"))
    (when (and (> overdue 0) (not (and (plist-member entry :agenda-overdue)
                                       (null (plist-get entry :agenda-overdue))))
               (memq target '(due both)))
      (let ((overdue-entry (list :title "Overdue" :type 'search-simple
                                 :pattern "due-date:overdue"))
            (face nil))
        (setq face (if (altodo--calendar-selection-p overdue-entry config
                                                     source-buffer)
                       'altodo-calendar-selected-face
                     'altodo-agenda-overdue-face))
        (when (and newline (not (string-empty-p overdue-label)))
          (insert indent (propertize overdue-label 'face face 'read-only t) "\n"))
        (insert detail-indent)
        (let ((start (point)))
          (insert (if newline
                      (number-to-string overdue)
                    (string-trim-right
                     (concat (altodo--pad-right overdue-label label-width)
                             (if (> label-width 0) " " "")
                             (number-to-string overdue)))))
          (make-text-button start (point)
                            'type 'button
                            'face face
                            'follow-link t
                            'action #'altodo-sidebar--apply-filter
                            'sidebar-entry overdue-entry
                            'help-echo nil
                            'mouse-face 'highlight))
        (insert "\n")))
    (dotimes (index days)
      (let* ((date (calendar-gregorian-from-absolute (+ today-absolute index)))
             (key (altodo--date-key date))
             (info (gethash key counts))
             (due (if (memq target '(due both)) (or (car info) 0) 0))
             (start (if (memq target '(start both)) (or (cdr info) 0) 0))
             (kind (altodo--day-kind info target))
             (label (pcase index (0 today-label) (1 tomorrow-label) (_ "")))
             (weekday (and show-weekday
                           (altodo--agenda-weekday-name
                            (calendar-day-of-week date))))
             (counts-text (string-join
                           (delq nil (list (and (> due 0) (format "D%d" due))
                                           (and (> start 0) (format "S%d" start))))
                           " "))
             (date-text (string-join
                         (delq nil (list (altodo--agenda-format-date date date-format)
                                         weekday
                                         (and (not (string-empty-p counts-text))
                                              counts-text)))
                         " "))
             (text (if newline
                       date-text
                     (string-trim-right
                      (concat (altodo--pad-right label label-width)
                              (if (> label-width 0) " " "")
                              date-text))))
             (day-entry (and kind (altodo--day-filter-entry date kind)))
             (face (cond ((and day-entry
                               (altodo--calendar-selection-p day-entry config
                                                             source-buffer))
                          'altodo-calendar-selected-face)
                         ((null kind) 'altodo-agenda-empty-face)
                         ((= index 0) 'altodo-agenda-today-face)
                         (t 'altodo-agenda-date-face))))
        (when (and newline (not (string-empty-p label)))
          (insert indent (propertize label 'face face 'read-only t) "\n"))
        (insert detail-indent)
        (if (null kind)
            (insert (propertize text 'face face 'read-only t))
          (let ((button-start (point)))
            (insert text)
            (make-text-button button-start (point)
                              'type 'button
                              'face face
                              'follow-link t
                              'action #'altodo-sidebar--apply-filter
                              'sidebar-entry day-entry
                              'help-echo nil
                              'mouse-face 'highlight)
            (when (> (length counts-text) 0)
              (add-face-text-property (- (point) (length counts-text)) (point)
                                      'altodo-agenda-count-face))))
        (insert "\n")))))

(defun altodo-sidebar--calendar-move (delta)
  "Change the month of the sidebar calendar by DELTA; 0 is this month."
  (let ((buffer (altodo--get-sidebar-buffer)))
    (when buffer
      (with-current-buffer buffer
        (setq altodo-sidebar--calendar-month
              (if (zerop delta)
                  nil
                (let* ((today (altodo--today-date-list))
                       (shown (or altodo-sidebar--calendar-month
                                  (cons (nth 0 today) (nth 2 today))))
                       (total (+ (* 12 (cdr shown)) (1- (car shown)) delta)))
                  (cons (1+ (mod total 12)) (/ total 12)))))))
    (altodo-sidebar-refresh)))

(defun altodo-sidebar-calendar-next ()
  "Show the next month in the sidebar calendar."
  (interactive)
  (altodo-sidebar--calendar-move 1))

(defun altodo-sidebar-calendar-previous ()
  "Show the previous month in the sidebar calendar."
  (interactive)
  (altodo-sidebar--calendar-move -1))

(defun altodo-sidebar-calendar-today ()
  "Show this month in the sidebar calendar."
  (interactive)
  (altodo-sidebar--calendar-move 0))

(defun altodo-sidebar--render (buffer config)
  "Render entries in BUFFER based on CONFIG.
Clears BUFFER and inserts all entries from CONFIG.
Uses the source buffer (altodo main buffer) for counting."
  (let ((source-buffer (plist-get config :source-buffer))
        (sidebar-window (get-buffer-window buffer)))
    ;; The state is buffer-local: read it in BUFFER, whichever buffer is
    ;; current.
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            ;; A count is computed once for each entry in a drawing.
            (altodo--count-cache (make-hash-table :test 'eq))
            ;; The saved combined predicate is used as it is.
            (combined-predicate
             (when (and altodo-sidebar-dynamic-count-enabled
                        (eq altodo-sidebar--selection-mode 'multiple))
               altodo-sidebar--current-combined-predicate))
            (combine-mode altodo-sidebar--combine-mode))
        (altodo--release-heading-markers)
        (erase-buffer)
        (unless (and source-buffer (buffer-live-p source-buffer))
          (setq altodo-sidebar--current-combined-predicate nil
                combined-predicate nil))
        (dolist (entry (plist-get config :entries))
          (let ((start (point-max)))
            (condition-case err
                (altodo-sidebar--insert-item entry config source-buffer
                                             sidebar-window combined-predicate
                                             combine-mode)
              ;; An entry that cannot be drawn is left out; the others are
              ;; still drawn.
              (error
               (delete-region start (point-max))
               (altodo--report-once
                (list :entry entry)
                "altodo: ignored the sidebar entry %S: %s"
                entry (error-message-string err))))))
        ;; Each entry ends with a newline; drop the last one so that the
        ;; sidebar does not end with an empty line.
        (goto-char (point-max))
        (when (and (> (point-max) (point-min)) (eq (char-before) ?\n))
          (delete-char -1))))))

(defun altodo-sidebar--insert-item (entry config source-buffer sidebar-window
                                         combined-predicate combine-mode)
  "Insert the sidebar ENTRY, expanding it if it is dynamic.
CONFIG, SOURCE-BUFFER, SIDEBAR-WINDOW, COMBINED-PREDICATE and COMBINE-MODE
are as in `altodo-sidebar--render'."
  (let ((type (plist-get entry :type)))
    (cond
     ((eq type 'calendar)
      (altodo-sidebar--insert-calendar entry config source-buffer
                                       sidebar-window))
     ((eq type 'agenda)
      (altodo-sidebar--insert-agenda entry config source-buffer
                                     sidebar-window))
     ((or (eq type 'dynamic) (equal type "dynamic"))
      (dolist (expanded (altodo--expand-dynamic-filter
                         entry source-buffer combined-predicate))
        (altodo-sidebar--insert-entry expanded config source-buffer
                                      sidebar-window combined-predicate
                                      combine-mode)))
     (t
      (altodo-sidebar--insert-entry entry config source-buffer sidebar-window
                                    combined-predicate combine-mode)))))

(defun altodo--make-repeated-pattern (pattern width)
  "Create a repeated PATTERN string to fill WIDTH display columns.
Returns the repeated pattern truncated or padded to WIDTH."
  (let ((pattern-width (string-width pattern)))
    (if (<= pattern-width 0)
        ""
      (let ((repeat-count (/ width pattern-width))
            (remainder (% width pattern-width)))
        (concat (apply #'concat (make-list repeat-count pattern))
                (substring pattern 0 (max 0 (/ (* remainder (length pattern)) pattern-width))))))))

(defun altodo--make-separator-with-title (title pattern available-width)
  "Create separator line with TITLE in center, filled with PATTERN.
AVAILABLE-WIDTH is in display columns (accounting for wide characters).
Returns the separator string or just TITLE if it doesn\\='t fit."
  (let* ((title-text (if (string-empty-p title) "" (concat " " title " ")))
         (title-width (string-width title-text)))
    (if (>= title-width available-width)
        title-text
      (let* ((remaining-width (max 0 (- available-width title-width)))
             (left-width (/ remaining-width 2))
             (right-width (- remaining-width left-width)))
        (concat (altodo--make-repeated-pattern pattern left-width)
                title-text
                (altodo--make-repeated-pattern pattern right-width))))))

(defun altodo--make-separator-line (sidebar-window indent title pattern)
  "Create a separator line for SIDEBAR-WINDOW with proper width calculation.
The line is INDENT columns indented and has the TITLE and PATTERN.
Returns the full separator line string."
  (let* ((window-width (if sidebar-window
                          (window-body-width sidebar-window)
                          (window-body-width (selected-window))))
         (available-width (max 1 (- window-width (string-width indent))))
         (separator-text (altodo--make-separator-with-title title pattern available-width)))
    (concat indent separator-text)))

(defun altodo-sidebar--insert-entry (entry config &optional source-buffer sidebar-window combined-predicate combine-mode)
  "Insert ENTRY into sidebar buffer based on CONFIG.
Creates a clickable button with appropriate indentation and face.
SOURCE-BUFFER is the main altodo buffer for counting matches.
SIDEBAR-WINDOW is the sidebar window for width calculation.
COMBINED-PREDICATE is the combined predicate for dynamic count calculation.
COMBINE-MODE is \\='and or \\='or, used to determine whether to apply
combined-predicate.
The row has the face of `altodo-sidebar--get-face'.  A selected or active
entry has that face on the whole row.  Otherwise the face is added only
where the title has no face of its own, such as the number of `%n'."
  (let* ((state (altodo-sidebar--entry-state entry))
         (title (altodo--format-sidebar-title entry source-buffer
                                              combined-predicate combine-mode))
         (type (plist-get entry :type))
         (nest (or (plist-get entry :nest) 0))
         (action (and (not (member type '(separator group-header comment nil)))
                      (or (plist-get entry :action)
                          #'altodo-sidebar--apply-filter)))
         (indent (make-string (* nest (plist-get config :indent)) ?\s))
         (face (altodo-sidebar--get-face entry config source-buffer
                                         combined-predicate combine-mode)))
    (if (eq type 'separator)
        ;; Fill the line with the repeated pattern, with the title if any.
        (insert (propertize (altodo--make-separator-line
                             sidebar-window indent title
                             (or (plist-get entry :pattern) "─"))
                            'face face 'read-only t))
      (insert (propertize indent 'face face))
      (let ((start (point)))
        (insert (if state (substring-no-properties title) title))
        (altodo--apply-face-to-unfaced-text start (point) face)
        (if action
            (make-text-button start (point)
                              'type 'button
                              'follow-link t
                              'action action
                              'sidebar-entry entry
                              'sidebar-config config
                              'help-echo nil
                              'mouse-face 'highlight)
          (put-text-property (line-beginning-position) (point) 'read-only t))))
    (insert "\n")))

(defun altodo-sidebar--make-display-action (config)
  "Create display action from CONFIG.
Returns display action (function . alist) per GNU Emacs manual."
  (let* ((position (plist-get config :position))
         ;; The sides of `display-buffer-in-side-window' are left, right,
         ;; top and bottom.
         (side (pcase position ('above 'top) ('below 'bottom) (_ position)))
         (size (plist-get config :width))
         (parameter (if (memq side '(top bottom)) 'window-height 'window-width)))
    `(display-buffer-in-side-window
      . ((side . ,side)
         (slot . 0)
         (dedicated . side)
         ;; A number below 1 is a ratio of the frame, 1 or more is the
         ;; number of columns (rows for the top and the bottom).
         ,@(when (and (numberp size) (> size 0))
             `((,parameter . ,(if (< size 1) size (round size)))))))))

(defun altodo-sidebar--setup-buffer (buffer _config)
  "Setup BUFFER for sidebar display using CONFIG.
Enables `altodo-sidebar-mode', sets read-only, and configures mode-line."
  (with-current-buffer buffer
    (altodo-sidebar-mode)
    (setq buffer-read-only t)
    ;; Setup sidebar-specific mode-line (must be after the mode)
    (if altodo-sidebar-hide-mode-line
        (setq-local mode-line-format nil)
      (setq-local mode-line-format
                  '("%e"
                    " "
                    (:eval (or altodo-sidebar-modeline-string ""))
                    " "
                    mode-line-end-spaces)))
    ;; Hide line numbers if configured
    (when altodo-sidebar-hide-line-numbers
      (when (fboundp 'display-line-numbers-mode)
        (display-line-numbers-mode -1))
      (setq-local display-line-numbers nil))))

(defvar altodo-sidebar-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") 'altodo-sidebar--apply-filter-at-point)
    (define-key map (kbd "SPC") 'altodo-sidebar--apply-filter-at-point)
    (define-key map (kbd "c") 'altodo-filter-clear)
    (define-key map (kbd "r") 'altodo-sidebar-refresh)
    (define-key map (kbd "q") 'altodo-sidebar-hide)
    (define-key map (kbd "n") 'next-line)
    (define-key map (kbd "p") 'previous-line)
    ;; Multiple filter selection keybindings
    (define-key map (kbd "s") 'altodo-sidebar-toggle-selection)
    (define-key map (kbd "C-c C-a") 'altodo-sidebar-set-and-mode)
    (define-key map (kbd "C-c C-o") 'altodo-sidebar-set-or-mode)
    (define-key map (kbd "C-c C-t") 'altodo-sidebar-toggle-combine-mode)
    (define-key map (kbd "C-<mouse-1>") 'altodo-sidebar-mouse-toggle-selection)
    (define-key map (kbd "}") 'altodo-sidebar-calendar-next)
    (define-key map (kbd "{") 'altodo-sidebar-calendar-previous)
    (define-key map (kbd ".") 'altodo-sidebar-calendar-today)
    (define-key map (kbd "?") 'altodo-sidebar-help)
    (define-key map (kbd "h") 'altodo-sidebar-help)
    map)
  "Keymap for altodo sidebar.")

(define-derived-mode altodo-sidebar-mode special-mode "altodo-sidebar"
  "Major mode of the altodo sidebar buffer.
The buffer is read-only and lists the filters, the calendar and the agenda
of an altodo buffer.  Select an entry with \\[altodo-sidebar--apply-filter-at-point].

\\{altodo-sidebar-mode-map}"
  :group 'altodo)

(defun altodo-sidebar-help ()
  "Show the key bindings of the altodo sidebar in a help window."
  (interactive)
  (with-help-window "*altodo-sidebar-help*"
    (princ "altodo sidebar\n\n")
    (princ (concat "Select a filter with RET or SPC.  Select several filters with s\n"
                   "and combine them with AND (C-c C-a) or OR (C-c C-o);\n"
                   "C-c C-t toggles AND/OR.  Clear the filter with c.\n\n"))
    (princ (substitute-command-keys "\\{altodo-sidebar-mode-map}"))))

(defun altodo-sidebar--apply-filter-at-point ()
  "Apply filter at point in sidebar."
  (interactive)
  (let ((button (button-at (point))))
    (if button
        (let ((inhibit-read-only t))
          (if (button-get button 'sidebar-entry)
              (altodo-sidebar--apply-filter button)
            ;; A button of another kind, such as a month button.
            (button-activate button)))
      (message "No filter at point"))))

(defun altodo-sidebar--get-face (entry _config &optional source-buffer combined-predicate combine-mode)
  "Return the face of the row of the filter ENTRY.
The current buffer is the sidebar.  CONFIG is not used.  SOURCE-BUFFER is
the altodo buffer, in which the count for `:face-rules' is taken.
COMBINED-PREDICATE and COMBINE-MODE make that count the same as the count in
the title (see `altodo--get-entry-count').
The first of these decides, from the highest priority:
1. `altodo-sidebar-selected-filter-face' or
   `altodo-sidebar-active-filter-face', see `altodo-sidebar--entry-state'
2. the first matching rule of `:face-rules', when `:count-format' is not nil
3. `:face'
4. the default face of the type, see `altodo-sidebar--default-face'
`:count-face-rules' and `:face-count' do not change the row; see
`altodo--count-face'."
  (pcase (altodo-sidebar--entry-state entry)
    ('selected 'altodo-sidebar-selected-filter-face)
    ('active 'altodo-sidebar-active-filter-face)
    (_
     (or (when (and (plist-get entry :face-rules)
                    (altodo--count-format-p entry))
           (altodo-sidebar--resolve-face
            (altodo--evaluate-face-rules
             (plist-get entry :face-rules)
             (altodo--get-entry-count entry source-buffer
                                      combined-predicate combine-mode))))
         (altodo-sidebar--resolve-face (plist-get entry :face))
         (altodo-sidebar--default-face (plist-get entry :type)
                                       (plist-get entry :nest))))))

(defun altodo-sidebar--resolve-face (face-spec)
  "Return FACE-SPEC as a value of the `face' text property, or nil.
FACE-SPEC can be:
- a face name, such as \\='bold
- a list of face names, such as \\='(bold error)
- a plist of face attributes, such as \\='(:foreground \"red\")
- a defface-style spec, such as \\='((t (:foreground \"red\"))); only
  its clause for all displays (the one with t) is used
Anything else, such as an odd plist, is invalid and gives nil."
  (cond
   ((null face-spec) nil)
   ((keywordp face-spec) nil)
   ((symbolp face-spec) face-spec)
   ((not (proper-list-p face-spec)) nil)
   ;; Plist of attributes.
   ((keywordp (car face-spec))
    (and (cl-evenp (length face-spec)) face-spec))
   ;; defface-style: the attributes of the `t' clause.
   ((consp (car face-spec))
    (let ((attributes (cadr (assq t face-spec))))
      (and (keywordp (car-safe attributes))
           (cl-evenp (length attributes))
           attributes)))
   ;; List of face names.
   ((cl-every (lambda (face) (and face (symbolp face) (not (keywordp face))))
              face-spec)
    face-spec)))

(defun altodo-sidebar--default-face (type _nest)
  "Get default face for TYPE and NEST level.
Returns appropriate face based on entry type."
  (cond
   ((eq type 'group-header) 'altodo-sidebar-group-header-face)
   ((memq type '(search-simple heading-jump)) 'altodo-sidebar-search-simple-face)
   ((eq type 'search-lambda) 'altodo-sidebar-search-lambda-face)
   ((eq type 'command) 'altodo-sidebar-command-face)
   ((eq type 'separator) 'altodo-sidebar-separator-face)
   ((or (eq type 'comment) (null type)) 'altodo-sidebar-comment-face)
   (t 'default)))

;; altodo-specific Functions

(defun altodo--get-sidebar-face-alist ()
  "Get sidebar face alist from .altodo-locals.el.
Returns alist of (face-name . face-spec) or nil."
  (let ((locals (altodo--load-locals-file)))
    (cdr (assq 'altodo-sidebar-face-alist locals))))

(defun altodo--register-sidebar-faces ()
  "Register sidebar faces from .altodo-locals.el to Emacs face list.
Converts face specs from altodo-sidebar-face-alist to defface."
  (let ((face-alist (altodo--get-sidebar-face-alist)))
    (dolist (entry face-alist)
      (let ((face-name (car entry))
            (face-spec (cdr entry)))
        ;; Define the face from FACE-SPEC unless FACE-NAME is already defined
        (unless (facep face-name)
          (custom-declare-face face-name face-spec
            (format "Sidebar face: %s" face-name)))))))

(defcustom altodo-locals-code-policy 'deny
  "How to treat code written in .altodo-locals.el.
The code is the `lambda' of a `search-lambda' entry, `:count-pattern-lambda',
and a `:command' other than the commands of this package.
`deny'    Never run it.  Selecting such an entry shows a message.
`confirm' Run it only when the SHA-256 of the file is in
          `altodo-trusted-locals'.  Selecting such an entry asks for trust.
`allow'   Always run it.
Allow it only for files that you trust."
  :group 'altodo
  :type '(choice (const :tag "Never run" deny)
                 (const :tag "Run after confirming the file" confirm)
                 (const :tag "Always run" allow)))

(defcustom altodo-trusted-locals nil
  "Alist of (FILE . SHA256) of .altodo-locals.el files trusted by the user.
Used when `altodo-locals-code-policy' is `confirm'.  FILE is an absolute path.
The trust ends when the content of the file changes."
  :group 'altodo
  :type '(alist :key-type file :value-type string))

(defun altodo--entry-has-code-p (entry)
  "Return non-nil if the sidebar ENTRY has code written by the user.
A `:command' that names a command of this package is not user code."
  (let ((command (plist-get entry :command)))
    (or (eq (plist-get entry :type) 'search-lambda)
        (plist-get entry :count-pattern-lambda)
        (and command
             (not (and (symbolp command)
                       (string-prefix-p "altodo-" (symbol-name command))
                       (commandp command)))))))

(defun altodo--locals-file-hash (file)
  "Return the SHA-256 of the content of FILE, or nil if FILE is unreadable."
  (when (file-readable-p file)
    (with-temp-buffer
      (set-buffer-multibyte nil)
      (insert-file-contents-literally file)
      (secure-hash 'sha256 (current-buffer)))))

(defun altodo--locals-file-trusted-p (file ask)
  "Return non-nil if FILE is trusted under the `confirm' policy.
When ASK is non-nil and FILE is not trusted, ask the user, and save the
SHA-256 of FILE to `altodo-trusted-locals' if the user trusts it."
  (let ((hash (altodo--locals-file-hash file)))
    (cond
     ((null hash) nil)
     ((equal (cdr (assoc file altodo-trusted-locals)) hash) t)
     ((and ask
           (y-or-n-p (format "Run the code in %s (SHA-256 %s)? "
                             file (substring hash 0 12))))
      (customize-save-variable
       'altodo-trusted-locals
       (cons (cons file hash)
             (cl-remove file altodo-trusted-locals :key #'car :test #'equal)))
      t))))

(defun altodo--entry-code-permitted-p (entry &optional ask)
  "Return non-nil if the code of the sidebar ENTRY may run.
An ENTRY without `:locals-code' (not from .altodo-locals.el) is permitted.
Otherwise `altodo-locals-code-policy' decides.  When ASK is non-nil, tell the
user why the code does not run, or ask for trust under the `confirm' policy."
  (let ((file (plist-get entry :locals-code)))
    (cond
     ((null file) t)
     ((eq altodo-locals-code-policy 'allow) t)
     ((and (eq altodo-locals-code-policy 'confirm)
           (altodo--locals-file-trusted-p file ask)))
     (t (when ask
          (message "The code in %s does not run (altodo-locals-code-policy: %s)"
                   file altodo-locals-code-policy))
        nil))))

(defvar altodo--locals-warnings nil
  "Alist ((FILE . MESSAGE) . MODIFICATION-TIME) of the warnings already shown.")

(defun altodo--warn-locals-once (file message)
  "Warn about MESSAGE for the locals FILE once per modification of FILE.
The settings are read each time the sidebar is drawn, so the same problem
would otherwise be reported at every redraw."
  (let* ((key (cons file message))
         (stamp (file-attribute-modification-time (file-attributes file)))
         (shown (assoc key altodo--locals-warnings)))
    (unless (and shown (equal (cdr shown) stamp))
      (setq altodo--locals-warnings
            (cons (cons key stamp)
                  (assoc-delete-all key altodo--locals-warnings)))
      (display-warning 'altodo (format "%s: %s" file message) :warning))))

(defvar altodo--locals-cache nil
  "Alist (FILE STAMP . DATA) of the .altodo-locals.el files read.
STAMP identifies the state of the file, so a changed file is read again.")

(defun altodo--locals-file-stamp (file)
  "Return the modification time, size and inode of FILE."
  (let ((attributes (file-attributes file)))
    (list (file-attribute-modification-time attributes)
          (file-attribute-size attributes)
          (file-attribute-inode-number attributes))))

(defun altodo--load-locals-file ()
  "Load .altodo-locals.el from the same directory as the current buffer.
Returns alist with configuration, or nil if the file is not found, cannot be
read, or is not an alist (a warning is shown once for the last two).
The sidebar asks for the settings at each drawing, so the content is kept
until the file changes."
  (when buffer-file-name
    (let* ((locals-file (expand-file-name ".altodo-locals.el"
                                          (file-name-directory buffer-file-name)))
           (stamp (and (file-exists-p locals-file)
                       (altodo--locals-file-stamp locals-file)))
           (cached (assoc locals-file altodo--locals-cache)))
      (cond
       ((null stamp) nil)
       ((and cached (equal (cadr cached) stamp)) (cddr cached))
       (t (let ((data (altodo--read-locals-file locals-file)))
            (setq altodo--locals-cache
                  (cons (cons locals-file (cons stamp data))
                        (assoc-delete-all locals-file altodo--locals-cache)))
            data))))))

(defun altodo--read-locals-file (locals-file)
  "Read LOCALS-FILE and return its alist, or nil with a warning."
  (condition-case err
      (let ((data (with-temp-buffer
                    (insert-file-contents locals-file)
                    ;; `#.' would run code before the policy applies.
                    (let ((read-eval nil))
                      (read (current-buffer))))))
        (if (and (proper-list-p data)
                 (cl-every (lambda (item)
                             (and (consp item) (symbolp (car item))))
                           data))
            data
          (altodo--warn-locals-once
           locals-file "ignored: the content must be an alist")
          nil))
    (error
     (altodo--warn-locals-once
      locals-file
      (format "cannot read: %s" (error-message-string err)))
     nil)))

(defun altodo--valid-filter-entry-p (entry)
  "Return non-nil if ENTRY is a plist with a string :title and a symbol :type."
  (and (proper-list-p entry)
       (keywordp (car entry))
       (stringp (plist-get entry :title))
       (symbolp (plist-get entry :type))))

(defun altodo--get-filter-patterns ()
  "Get filter patterns from .altodo-locals.el.
Returns list of pattern plists or nil if not found.  An entry that is not a
plist with a string :title is ignored, with a warning shown once."
  (let* ((file (expand-file-name ".altodo-locals.el"
                                 (file-name-directory (or buffer-file-name
                                                          default-directory))))
         (patterns (cdr (assq 'altodo-filter-patterns
                              (altodo--load-locals-file))))
         (valid (and (proper-list-p patterns)
                     (seq-filter #'altodo--valid-filter-entry-p patterns))))
    (when (and patterns
               (or (not (proper-list-p patterns))
                   (/= (length valid) (length patterns))))
      (altodo--warn-locals-once
       file
       (format "ignored %d invalid entries of altodo-filter-patterns (an entry must be a plist with a string :title)"
               (if (proper-list-p patterns)
                   (- (length patterns) (length valid))
                 1))))
    (mapcar (lambda (entry)
              (if (altodo--entry-has-code-p entry)
                  (append entry (list :locals-code file))
                entry))
            valid)))

(defun altodo--get-locals-value (key)
  "Get value for KEY from .altodo-locals.el.
Returns value or nil if not found."
  (let ((locals (altodo--load-locals-file)))
    (cdr (assq key locals))))

(defun altodo--heading-level ()
  "Get heading level of current line.
Returns integer (1, 2, 3, ...) if current line is a heading, nil otherwise.
Supports both ATX (# ## ###) and Setext (=== or ---) syntax."
  (save-excursion
    (beginning-of-line)
    ;; Check ATX syntax (CommonMark 0-3 leading spaces)
    (if (looking-at "^ \\{0,3\\}\\(#+\\)[ \t]+")
        (length (match-string 1))
      ;; Check Setext syntax (next line).  `forward-line' returns 0 only
      ;; when there is a next line, so no line counting is needed.
      (when (and (zerop (forward-line 1))
                 (looking-at "^\\(=+\\|-+\\)[ \t]*$"))
        (if (looking-at "^=+")
            1
          2)))))


(defun altodo--compute-all-heading-ranges ()
  "Compute all heading ranges in buffer and cache them.
Returns alist of (heading-text . (start . end)), in buffer order.
The range of a heading starts at the line after the heading (after the
underline for a Setext heading) and ends before the next heading of the
same or a higher level, or at the end of the buffer.  The buffer is scanned
once."
  (let ((entries nil)
        (open nil))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((level (altodo--heading-level)))
          (when (and level (altodo--line-heading-p))
            (let ((line-start (line-beginning-position)))
              ;; This heading ends the open headings of the same or a
              ;; deeper level.
              (while (and open (<= level (car (car open))))
                (setcdr (cdr (cdr (pop open))) line-start))
              (let ((entry
                     (if (looking-at "^ \\{0,3\\}#+[ \t]+\\(.+\\)$")
                         (cons (match-string-no-properties 1)
                               (cons (line-beginning-position 2) nil))
                       ;; Setext heading: the range starts after the underline.
                       (cons (buffer-substring-no-properties
                              (line-beginning-position) (line-end-position))
                             (cons (line-beginning-position 3) nil)))))
                (push entry entries)
                (push (cons level entry) open)))))
        (forward-line 1))
      (dolist (item open)
        (setcdr (cdr (cdr item)) (point-max))))
    (setq altodo--heading-cache-tick (buffer-chars-modified-tick)
          altodo--heading-range-table (make-hash-table :test 'equal))
    (setq altodo--heading-cache (nreverse entries))))


(defun altodo--line-in-heading-range-with-filter-p (heading-regexp &optional _include-children headings-option)
  "Check if current line should be displayed based on heading filter.
HEADING-REGEXP: regexp searched in the text of each heading; the lines
under every heading with a match, including its child headings, are in range
INCLUDE-CHILDREN: ignored, child headings are always included
HEADINGS-OPTION: \\='all, \\='all-without-heading-line, \\='only-tasks,
\\='only-tasks-without-heading-line (default: \\='only-tasks)
Returns t if line should be displayed, nil otherwise."
  (let ((position (point))
        (headings-option (or headings-option 'only-tasks)))
    (when (seq-some (lambda (range)
                      (and (>= position (car range))
                           (< position (cdr range))))
                    (altodo--heading-ranges-matching heading-regexp))
      (let ((is-heading (altodo--heading-level))
            (is-line-with-content (or (altodo--task-p)
                                      (altodo--comment-p)
                                      (altodo--multiline-comment-p))))
        (pcase headings-option
          ('all t)
          ('all-without-heading-line (not is-heading))
          ((or 'only-tasks 'only-tasks-without-heading-line)
           (and is-line-with-content (not is-heading)))
          (_ nil))))))

(defun altodo--get-multiline-comment-range ()
  "Get range of multiline comments following current line.
Returns (start . end) cons cell or nil if no multiline comments follow.
Assumes current line is a task or comment line."
  (save-excursion
    (forward-line 1)
    (let ((start (line-beginning-position))
          (end nil))
      ;; Collect multiline comment lines
      (while (and (not (eobp))
                  (altodo--multiline-comment-p))
        (forward-line 1))
      (setq end (point))

      (if (> end start)
          (cons start end)
        nil))))

(defun altodo--line-has-multiline-comment-p ()
  "Check if current line has multiline comments.
Returns t if current task/comment line has multiline comments, nil otherwise."
  (and (or (altodo--task-p) (altodo--comment-p))
       (altodo--get-multiline-comment-range)
       t))

(defun altodo--multiline-comment-contains-regexp-p (regexp)
  "Check if multiline comments contain REGEXP.
Returns t if current task/comment line has multiline comments containing
REGEXP, nil otherwise."
  (let ((range (altodo--get-multiline-comment-range)))
    (when range
      (save-excursion
        (goto-char (car range))
        (re-search-forward regexp (cdr range) t)))))

;;; seq-tasks Helper Functions

(defun altodo--line-extract-tag-value (tag)
  "Extract TAG:VALUE from current line.
Returns VALUE string or nil if not found.
TAG should be a string like \"dep\" (without #).
Returns plain text without any face properties."
  (save-excursion
    (beginning-of-line)
    (when (re-search-forward (format "#%s:\\([a-zA-Z0-9_-]+\\)" (regexp-quote tag)) (line-end-position) t)
      (substring-no-properties (match-string 1)))))

(defun altodo--person-tag-regex ()
  "Return regex pattern for matching @person tags.
Matches @person with support for ASCII and multi-byte characters.
Excludes space characters only (@ [ ] are allowed in person names)."
  "@\\([a-zA-Z0-9_\\-]+\\|[^[:space:]]+\\)")

(defun altodo--line-task-body ()
  "Extract task body from current line.
Returns the text after the task bracket (e.g., \\='[ ]\\=' or \\='[x]\\=').
Returns nil if current line is not a task line.
Returns plain text without any face properties."
  (when (altodo--task-p)
    (save-excursion
      (beginning-of-line)
      (when (re-search-forward "^[ ]*\\[[^]]*\\][ ]*\\(.*\\)$" (line-end-position) t)
        (substring-no-properties (match-string 1))))))

(defconst altodo--person-in-body-regex
  "\\(?:^\\|[[:space:]]\\)@\\([^[:space:]]+\\)"
  "Regexp for @person in a task body; group 1 is the name.
The @ must be at the beginning or after a space.")


(defun altodo--line-extract-all-tags (tag-mode)
  "Extract all tags from current line based on TAG-MODE.
TAG-MODE: \"all\" (both), \"name-only\" (names only), \"with-value\" (value
tags only).
Returns list of tag strings (without #).
Excludes inline code spans and requires trailing whitespace or end of line."
  (let* ((raw (buffer-substring-no-properties
               (line-beginning-position) (line-end-position)))
         (line (altodo--mask-inline-code raw))
         (tags nil)
         (with-value-names nil)
         (pos 0))
    ;; Extract the tags with a value
    (while (string-match altodo-tag-with-value-regex line pos)
      (let* ((mstart (match-beginning 0))
             (mend (match-end 2))
             (name (substring (match-string 1 line) 1))
             (value (match-string 2 line)))
        (if (altodo--string-tag-end-ok-p line mend)
            (progn
              (when (and (string-prefix-p "\"" value) (string-suffix-p "\"" value))
                (setq value (substring value 1 -1)))
              (push name with-value-names)
              (cond
               ((equal tag-mode "name-only")
                (push name tags))
               ((member tag-mode '("all" "with-value"))
                (push (concat name ":" value) tags)))
              (setq pos mend))
          (setq pos (1+ mstart)))))
    ;; Extract the tags without a value (not in with-value mode)
    (unless (equal tag-mode "with-value")
      (setq pos 0)
      (while (string-match altodo-tag-without-value-regex line pos)
        (let* ((mstart (match-beginning 0))
               (mend (match-end 1))
               (name (substring (match-string 1 line) 1)))
          (if (altodo--string-tag-end-ok-p line mend)
              (progn
                (unless (member name with-value-names)
                  (push name tags))
                (setq pos mend))
            (setq pos (1+ mstart))))))
    (nreverse tags)))

(defun altodo--line-extract-all-persons ()
  "Extract all @person tags from current line\\='s task body.
Returns list of person name strings (without @)."
  (let ((body (altodo--line-task-body))
        (persons nil))
    (when body
      (let ((start 0))
        (while (string-match altodo--person-in-body-regex body start)
          (let ((person (match-string 1 body)))
            (unless (or (string-match "^\\]" person)
                        (string-match "^\\[" person))
              (push (substring-no-properties person) persons)))
          (setq start (match-end 0)))))
    (nreverse persons)))


(defun altodo--excluded-p (value exclusions)
  "Return non-nil if VALUE is one of EXCLUSIONS.
The comparison ignores the case and a leading `#' or `@' of an exclusion.
Signal an error if EXCLUSIONS is not a list of strings."
  (unless (and (proper-list-p exclusions) (seq-every-p #'stringp exclusions))
    (error "Exclusions must be a list of strings: %S" exclusions))
  (let ((value (downcase value)))
    (seq-some (lambda (exclusion)
                (string= value (downcase (string-remove-prefix
                                          "#" (string-remove-prefix
                                               "@" exclusion)))))
              exclusions)))

(defun altodo--should-exclude-value (value dynamic-type exclude-person exclude-tag exclude-tag-value)
  "Check if VALUE should be excluded based on DYNAMIC-TYPE.
The lists EXCLUDE-PERSON, EXCLUDE-TAG and EXCLUDE-TAG-VALUE are the exclusions.
A person is excluded by its name, a tag by its name (the part before the
first `:' of VALUE) and a tag with a value by NAME:VALUE.
Return t if value should be excluded, nil otherwise."
  (cond
   ((equal dynamic-type "person")
    (and exclude-person (altodo--excluded-p value exclude-person)))
   ((equal dynamic-type "tag")
    (or (and exclude-tag
             (altodo--excluded-p (car (split-string value ":")) exclude-tag))
        (and exclude-tag-value (string-search ":" value)
             (altodo--excluded-p value exclude-tag-value))))))

(defun altodo--extract-dynamic-values (dynamic-type &optional tag-mode)
  "Extract values of DYNAMIC-TYPE from current line.
TAG-MODE: \"all\", \"name-only\" (default), \"with-value\".
Returns list of value strings."
  (cond
   ((equal dynamic-type "person")
    (altodo--line-extract-all-persons))
   ((equal dynamic-type "tag")
    (altodo--line-extract-all-tags (or tag-mode "name-only")))
   ;; The dates are "-> DATE" and "DATE ->", as the DSL `due-date' and
   ;; `start-date' see them, in the form YYYY-MM-DD.  A date that does not
   ;; exist would make the pattern of its entry invalid.
   ((member dynamic-type '("due" "start"))
    (let ((date (altodo--line-date-value (intern dynamic-type))))
      (when (and date (altodo--parse-normalized-date date))
        (list date))))))

(defun altodo--collect-dynamic-values-with-exclude (dynamic-type source-buffer &optional tag-mode exclude-person exclude-tag exclude-tag-value predicate)
  "Collect values of DYNAMIC-TYPE from SOURCE-BUFFER with exclusions.
TAG-MODE: \"all\", \"name-only\" (default), \"with-value\".
EXCLUDE-PERSON, EXCLUDE-TAG, EXCLUDE-TAG-VALUE are lists of patterns to exclude.
PREDICATE is an optional predicate function to filter lines (called at line
beginning).
Returns alist of (value . count)."
  (with-current-buffer source-buffer
    ;; Persons and tags are the same whatever the case (the patterns
    ;; `person:' and `tag:' ignore it): one value, written as in its first use.
    (let ((values (make-hash-table :test 'equal))
          (spellings (make-hash-table :test 'equal))
          (ignore-case (member dynamic-type '("person" "tag"))))
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (when (and (altodo--task-p)
                     (or (not predicate) (funcall predicate)))
            (dolist (value (altodo--extract-dynamic-values dynamic-type tag-mode))
              (when (not (altodo--should-exclude-value value dynamic-type
                                                      exclude-person exclude-tag exclude-tag-value))
                (let ((key (if ignore-case (downcase value) value)))
                  (unless (gethash key spellings)
                    (puthash key value spellings))
                  (puthash key (1+ (gethash key values 0)) values)))))
          (forward-line 1)))
      (let ((result nil))
        (maphash (lambda (k v) (push (cons (gethash k spellings) v) result))
                 values)
        result))))

(defun altodo--dynamic-value-text (value dynamic-type)
  "Return VALUE of DYNAMIC-TYPE as it is shown and used in a pattern.
A date (type `due' or `start') is collected as YYYY-MM-DD, which sorts by
time, and is written in `altodo-date-format'."
  (if (member dynamic-type '("due" "start"))
      (format-time-string (or altodo-date-format "%Y-%m-%d")
                          (altodo--parse-normalized-date value))
    value))

(defun altodo--sort-dynamic-values (alist sort-by)
  "Sort ALIST by SORT-BY.\n\"alpha\" for alphabetical, \"count\" for count descending."
  (sort alist
        (if (equal sort-by "count")
            ;; The names break a tie, so the order does not depend on the
            ;; order of the hash table.
            (lambda (a b) (or (> (cdr a) (cdr b))
                              (and (= (cdr a) (cdr b))
                                   (string< (downcase (car a))
                                            (downcase (car b))))))
          (lambda (a b) (string< (downcase (car a)) (downcase (car b)))))))

(defun altodo--limit-dynamic-values (alist limit)
  "Limit ALIST to LIMIT rows.  If LIMIT is nil or 0, return all."
  (if (and (integerp limit) (> limit 0))
      (cl-subseq alist 0 (min limit (length alist)))
    alist))

(defun altodo--collect-headings (count-open)
  "Return the headings of the current buffer in buffer order.
Each element is a list (TEXT LEVEL POSITION OPEN-COUNT).  ATX and Setext
headings are collected; lines in a fenced code block are skipped.
When COUNT-OPEN is non-nil, OPEN-COUNT is the number of tasks that are
neither done nor cancelled, from the heading to the next heading of any
level.  Otherwise it is 0."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (or (altodo--yaml-front-matter-end-pos) (point-min)))
      (let ((headings nil)
            (in-fence nil))
        (while (not (eobp))
          (cond
           ((looking-at "^ \\{0,3\\}\\(?:```\\|~~~\\)")
            (setq in-fence (not in-fence)))
           (in-fence)
           ((looking-at "^ \\{0,3\\}\\(#+\\)[ \t]+\\(.+\\)$")
            (push (list (match-string-no-properties 2)
                        (length (match-string 1))
                        (line-beginning-position)
                        0)
                  headings))
           ((and count-open headings (looking-at altodo-task-regex))
            (unless (member (match-string 2) (list altodo-state-done
                                                   altodo-state-cancelled))
              (cl-incf (nth 3 (car headings)))))
           ;; Setext heading: a text line followed by "===" or "---".
           ((and (looking-at "^[^ \t\n]")
                 (memq (char-after (1+ (line-end-position))) '(?= ?-))
                 (not (looking-at altodo-comment-regex))
                 (save-excursion
                   (forward-line 1)
                   (looking-at "^\\(=+\\|-+\\)[ \t]*$")))
            (push (list (buffer-substring-no-properties
                         (line-beginning-position) (line-end-position))
                        (save-excursion
                          (forward-line 1)
                          (if (eq (char-after) ?=) 1 2))
                        (line-beginning-position)
                        0)
                  headings)
            (forward-line 1)))
          (forward-line 1))
        (nreverse headings)))))

(defun altodo--heading-indent-offset (level indent-by-level)
  "Return the number of extra indent levels of a heading of LEVEL.
INDENT-BY-LEVEL is nil (no extra indent), t (indent from level 2), or an
integer N: the headings up to level N are not indented and a deeper
heading is indented by LEVEL minus N steps.  An integer below 1 is
treated like t."
  (cond
   ((null indent-by-level) 0)
   (t (max 0 (- level (if (integerp indent-by-level)
                          (max 1 indent-by-level)
                        1))))))

(defvar-local altodo--heading-markers nil
  "Markers made for the `heading-jump' entries of the last drawing.
The sidebar releases them before it draws again, because a marker of a
buffer is updated at each edit until it is released or collected.")

(defun altodo--release-heading-markers ()
  "Release the markers in `altodo--heading-markers'."
  (mapc (lambda (marker) (set-marker marker nil)) altodo--heading-markers)
  (setq altodo--heading-markers nil))

(defun altodo--inherited-properties (entry excluded)
  "Return the properties of the dynamic ENTRY as a plist, except EXCLUDED.
The expanded entries take them over, so that :face-rules, :display-context
and the like work as they do for an entry that is not dynamic."
  (let (result)
    (cl-loop for (key value) on entry by #'cddr
             unless (memq key excluded)
             do (setq result (nconc result (list key value))))
    result))

(defconst altodo--dynamic-own-properties
  '(:title :type :pattern :nest :count-format :action :command :marker
    :count-pattern-simple :count-pattern-lambda :dynamic-type
    :tag-mode :tag-ignore-value :sort-by :sort :limit :level :indent-by-level
    :exclude-person :exclude-tag :exclude-tag-value)
  "Properties of a dynamic entry that its expanded entries do not take over.")

(defun altodo--expand-heading-filter (entry source-buffer)
  "Expand the heading filter ENTRY to `heading-jump' entries.
The headings are taken from SOURCE-BUFFER in buffer order.  The count of
`%n' (tasks neither done nor cancelled) is computed only when :title
contains `%n' and :count-format is not nil."
  (when (buffer-live-p source-buffer)
    (let* ((title (plist-get entry :title))
           (levels (let ((value (plist-get entry :level)))
                     (if (listp value) value (list value))))
           (limit (plist-get entry :limit))
           (count-p (and (altodo--count-format-p entry)
                         (or (string-match-p "%n" title)
                             (plist-get entry :face-rules)
                             (plist-get entry :count-face-rules))))
           (inherited (altodo--inherited-properties
                       entry (cons :face-count altodo--dynamic-own-properties)))
           (indent-by-level (if (plist-member entry :indent-by-level)
                                (plist-get entry :indent-by-level)
                              t))
           (nest (or (plist-get entry :nest) 0))
           (headings (with-current-buffer source-buffer
                       (altodo--collect-headings count-p))))
      (when levels
        (setq headings (seq-filter (lambda (heading)
                                     (memq (nth 1 heading) levels))
                                   headings)))
      (when (and (integerp limit) (> limit 0))
        (setq headings (seq-take headings limit)))
      (mapcar
       (lambda (heading)
         (pcase-let ((`(,text ,level ,position ,open-count) heading))
           `(:title ,(replace-regexp-in-string
                      "%[snl]"
                      (lambda (placeholder)
                        (pcase (aref placeholder 1)
                          (?s text)
                          (?l (number-to-string level))
                          (_ (if (not count-p)
                                 placeholder
                               (let ((count-face
                                      (altodo--count-face entry open-count))
                                     (count-text (number-to-string open-count)))
                                 (if count-face
                                     (propertize count-text 'face count-face)
                                   count-text))))))
                      title t t)
             :type heading-jump
             :nest ,(+ nest (altodo--heading-indent-offset level indent-by-level))
             :marker ,(let ((marker (set-marker (make-marker) position
                                                source-buffer)))
                        (push marker altodo--heading-markers)
                        marker)
             ,@(when count-p `(:count-format t :count-value ,open-count))
             ,@inherited)))
       headings))))

(defun altodo--format-placeholder (text replacements)
  "Replace placeholders in TEXT with REPLACEMENTS.
REPLACEMENTS is alist of (placeholder . value).
Returns plain text without any face properties."
  (let ((result (substring-no-properties text)))
    (dolist (replacement replacements result)
      (let ((placeholder (car replacement))
            (value (substring-no-properties (format "%s" (cdr replacement)))))
        (setq result (replace-regexp-in-string
                      (regexp-quote (format "%%%s" placeholder))
                      value result t t))))))

(defun altodo--expand-dynamic-filter (entry source-buffer &optional combined-predicate)
  "Expand dynamic filter ENTRY to actual filter entries using SOURCE-BUFFER.
If COMBINED-PREDICATE is provided, filter values based on combined predicate."
  (let ((type (plist-get entry :dynamic-type)))
    ;; A symbol, such as `person', is the same as the string "person".
    (when (and type (symbolp type))
      (setq entry (plist-put (copy-sequence entry) :dynamic-type
                             (symbol-name type))))
    (if (equal (plist-get entry :dynamic-type) "heading")
        (altodo--expand-heading-filter entry source-buffer)
      (altodo--expand-value-filter entry source-buffer combined-predicate))))

(defun altodo--expand-value-filter (entry source-buffer &optional combined-predicate)
  "Expand the dynamic filter ENTRY that collects values to filter entries.
SOURCE-BUFFER and COMBINED-PREDICATE are as in `altodo--expand-dynamic-filter'."
  (let* ((dynamic-type (plist-get entry :dynamic-type))
         (tag-mode (or (plist-get entry :tag-mode)
                       (when (plist-get entry :tag-ignore-value) "name-only")
                       "name-only"))
         (sort-by (or (plist-get entry :sort-by) "alpha"))
         (limit (plist-get entry :limit))
         (count-format (altodo--count-format-p entry))
         (nest (or (plist-get entry :nest) 0))
         (inherited (altodo--inherited-properties
                     entry altodo--dynamic-own-properties))
         (title (plist-get entry :title))
         (exclude-person (plist-get entry :exclude-person))
         (exclude-tag (plist-get entry :exclude-tag))
         (exclude-tag-value (plist-get entry :exclude-tag-value))
         ;; Collect the values under a combined filter
         (alist (altodo--collect-dynamic-values-with-exclude
                 dynamic-type source-buffer tag-mode
                 exclude-person exclude-tag exclude-tag-value combined-predicate))
         (sorted (altodo--sort-dynamic-values alist sort-by))
         (limited (altodo--limit-dynamic-values sorted limit)))
    (mapcar (lambda (item)
              (let* ((value (altodo--dynamic-value-text (car item)
                                                        dynamic-type))
                     ;; Only %s is replaced; %n is computed by `altodo--format-sidebar-title'
                     (entry-title (altodo--format-placeholder
                                   title `(("s" . ,value))))
                     (pattern (cond
                               ((equal dynamic-type "person")
                                (format "person:%s" value))
                               ((equal dynamic-type "due")
                                (format "due-date:%s" value))
                               ((equal dynamic-type "start")
                                (format "start-date:%s" value))
                               (t (format "tag:%s" value)))))
                `(:title ,entry-title
                  :type search-simple
                  :pattern ,pattern
                  :nest ,nest
                  ,@(when count-format `(:count-format ,count-format))
                  ,@inherited)))
            limited)))

(defun altodo--find-line-with-tag (tag value)
  "Find line number with #TAG:VALUE.
Returns line number (1-based) or nil if not found."
  (save-excursion
    (goto-char (point-min))
    (when (re-search-forward (format "#%s:%s\\(?:[ \t]\\|$\\)"
                                     (regexp-quote tag) (regexp-quote value))
                             nil t)
      (line-number-at-pos))))

(defun altodo-goto-dependency ()
  "Jump to dependency target line.
If current line has #dep:xxx, jump to line with #id:xxx."
  (interactive)
  (let ((dep-id (altodo--line-extract-tag-value "dep")))
    (if dep-id
        (let ((target-line (altodo--find-line-with-tag "id" dep-id)))
          (if target-line
              (progn
                (goto-char (point-min))
                (forward-line (1- target-line))
                (message "Jumped to dependency: #id:%s" dep-id))
            (message "Dependency target not found: #id:%s" dep-id)))
      (message "No dependency tag found on current line"))))

(defun altodo--has-seq-tasks-tag ()
  "Check if current line has #seq-tasks tag."
  (save-excursion
    (beginning-of-line)
    ;; The whole tag name: `#seq-tasks-foo' is another tag.
    (re-search-forward "\\(?:^\\|[ \t]\\)#seq-tasks\\(?:[ \t]\\|$\\)"
                       (line-end-position) t)))

(defun altodo--is-seq-tasks-child-blocked-p ()
  "Return non-nil if the current line is a blocked child of a seq-tasks task.
A child of a task with the tag #seq-tasks is blocked while the sibling
right above it is neither done nor cancelled.  The first child is never
blocked.  A task without indentation has no parent, so it is not checked;
searching for its parent would scan up to the beginning of the buffer."
  (when (and (> (altodo--get-current-indent) 0)
             (altodo--seq-tasks-above-p)
             (altodo--task-p))
    (let* ((indent (altodo--get-current-indent))
           ;; Only the task lines with this indentation or less: the search
           ;; skips the lines of the descendants of the siblings.
           (task-regex (format "^\\( \\{0,%d\\}\\)\\[\\([%s ]?\\)\\]"
                               indent (regexp-quote altodo-task-state-chars)))
           (previous-sibling-open nil)
           (previous-sibling-seen nil)
           (parent-is-seq-tasks nil)
           (done nil))
      (save-excursion
        (beginning-of-line)
        (while (and (not done) (re-search-backward task-regex nil t))
          (let ((state (match-string 2))
                (line-indent (- (match-end 1) (match-beginning 1))))
            (cond
             ((and (= line-indent indent) (not previous-sibling-seen))
              (setq previous-sibling-seen t
                    previous-sibling-open
                    (not (altodo--task-is-completed
                          (altodo--normalize-state state)))))
             ((< line-indent indent)
              (setq done t
                    parent-is-seq-tasks
                    (and (= line-indent (- indent altodo-indent-size))
                         (altodo--has-seq-tasks-tag))))))))
      (and parent-is-seq-tasks previous-sibling-open))))

(defvar-local altodo--first-seq-tasks-line nil
  "The start of the first line with #seq-tasks, as (KEY . POSITION), or nil.
POSITION is nil if the buffer has no such line.  KEY is as for
`altodo--id-index'.")

(defun altodo--seq-tasks-above-p ()
  "Return non-nil if a line with #seq-tasks may be above the current line.
Most files have no such line, so the fontification does not look for a
parent that cannot exist."
  (let ((key (list (buffer-chars-modified-tick) (point-min) (point-max))))
    (unless (equal (car altodo--first-seq-tasks-line) key)
      (setq altodo--first-seq-tasks-line
            (cons key
                  (save-excursion
                    (goto-char (point-min))
                    (when (re-search-forward
                           "\\(?:^\\|[ \t]\\)#seq-tasks\\(?:[ \t]\\|$\\)" nil t)
                      (line-beginning-position))))))
    (let ((first (cdr altodo--first-seq-tasks-line)))
      (and first (< first (line-beginning-position))))))

;;; Helper: face of text

(defun altodo--apply-face-to-unfaced-text (start end face)
  "Apply FACE to text between START and END that lacks face property."
  (let ((pos start))
    (while (< pos end)
      (let ((next (or (next-single-property-change pos 'face nil end) end)))
        (unless (get-text-property pos 'face)
          (put-text-property pos next 'face face))
        (setq pos next)))))

;;; Sidebar Title Expansion

(defvar altodo--reported-face-rules nil
  "Invalid face rules that were reported, so that each is reported once.")

(defvar altodo--reported-messages nil
  "Keys of the messages that `altodo--report-once' showed.")

(defun altodo--report-once (key format &rest args)
  "Show the message FORMAT with ARGS once for each KEY (compared by `equal')."
  (unless (member key altodo--reported-messages)
    (push key altodo--reported-messages)
    (apply #'message format args)))

(defun altodo--report-invalid-face-rule (rule)
  "Show a message that the face RULE is invalid, once for each RULE."
  (unless (member rule altodo--reported-face-rules)
    (push rule altodo--reported-face-rules)
    (message "altodo: ignored the invalid face rule %S" rule)))

(defun altodo--face-rule-valid-p (rule)
  "Return non-nil if RULE has the form (OP NUMBER FACE).
OP is one of the comparison operators.  Only these are called: the rules
may come from .altodo-locals.el."
  (and (proper-list-p rule)
       (= (length rule) 3)
       (memq (nth 0 rule) '(< > <= >= = /=))
       (numberp (nth 1 rule))))

(defun altodo--evaluate-face-rules (rules count)
  "Evaluate RULES against COUNT, return first matching face or nil.
RULES: ((OP N FACE) ...) e.g. ((>= 10 \\='face1) (>= 1 \\='face2) (= 0
\\='face3)).  An invalid rule is skipped and reported once."
  (cond
   ((not (proper-list-p rules))
    (altodo--report-invalid-face-rule rules)
    nil)
   ((integerp count)
    (catch 'found
      (dolist (rule rules)
        (cond
         ((not (altodo--face-rule-valid-p rule))
          (altodo--report-invalid-face-rule rule))
         ((funcall (nth 0 rule) count (nth 1 rule))
          (throw 'found (nth 2 rule)))))))))

(defvar altodo--count-cache nil
  "Hash table (ENTRY to count) while the sidebar is drawn, otherwise nil.
The buffer does not change during a drawing, so the title and the face of an
entry can share one count.")

(defvar-local altodo--count-memo nil
  "Counts of the filter entries in this buffer, as (STAMP . TABLE).
TABLE maps an entry to its count without a combined predicate.  It is used
while STAMP is the same, see `altodo--count-memo-stamp'.")

(defun altodo--count-memo-stamp ()
  "Return what the counts of the current buffer depend on.
These are the text, the narrowing and today (for dates), so a click, a
selection or a change of AND/OR does not count the buffer again."
  (list (buffer-chars-modified-tick) (point-min) (point-max)
        (altodo--today-date-list)))

(defun altodo--count-memoizable-p (entry)
  "Return non-nil if the count of ENTRY depends only on the buffer.
A function as the pattern may read anything, so its count is not kept."
  (seq-every-p (lambda (key)
                 (let ((value (plist-get entry key)))
                   (or (null value) (stringp value))))
               '(:pattern :count-pattern-simple :count-pattern-lambda)))

(defun altodo--memoized-entry-count (entry source-buffer)
  "Return the count of ENTRY in SOURCE-BUFFER, kept while the buffer is the same."
  (with-current-buffer (or source-buffer (current-buffer))
    (let ((stamp (altodo--count-memo-stamp)))
      (unless (equal (car altodo--count-memo) stamp)
        (setq altodo--count-memo (cons stamp (make-hash-table :test 'equal))))
      (let ((cached (gethash entry (cdr altodo--count-memo) 'miss)))
        (if (not (eq cached 'miss))
            cached
          (let ((count (altodo--compute-entry-count entry source-buffer)))
            ;; nil: the code of ENTRY is not permitted to run (yet).
            (when (and count (altodo--count-memoizable-p entry))
              (puthash entry count (cdr altodo--count-memo)))
            count))))))

(defun altodo--get-entry-count (entry &optional source-buffer combined-predicate combine-mode)
  "Get match count for ENTRY from SOURCE-BUFFER, using `altodo--count-cache'.
COMBINED-PREDICATE and COMBINE-MODE are as in `altodo--compute-entry-count'.
Without COMBINED-PREDICATE the count is also kept while the buffer does not
change (`altodo--memoized-entry-count')."
  (let ((compute
         (lambda ()
           (if combined-predicate
               (altodo--compute-entry-count entry source-buffer
                                            combined-predicate combine-mode)
             (altodo--memoized-entry-count entry source-buffer)))))
    (if (null altodo--count-cache)
        (funcall compute)
      (let ((cached (gethash entry altodo--count-cache 'miss)))
        (if (not (eq cached 'miss))
            cached
          (puthash entry (funcall compute) altodo--count-cache))))))

(defun altodo--compute-entry-count (entry &optional source-buffer combined-predicate combine-mode)
  "Get match count for ENTRY from SOURCE-BUFFER.
If COMBINED-PREDICATE is provided, count only lines matching both ENTRY and
COMBINED-PREDICATE.
COMBINE-MODE is \\='and or \\='or, used to determine whether to apply
combined-predicate.
Returns integer (number of matching lines), or nil if the code of ENTRY
is not permitted to run.  An entry with :count-value (an expanded heading)
has the count already."
  (when (altodo--entry-code-permitted-p entry)
    (if (plist-member entry :count-value)
        (plist-get entry :count-value)
      (let* ((type (plist-get entry :type))
             (pattern (plist-get entry :pattern))
             (count-pattern-simple (plist-get entry :count-pattern-simple))
             (count-pattern-lambda (plist-get entry :count-pattern-lambda))
             ;; Only the task lines are counted unless the entry says nil.
             (exclude-others (if (plist-member entry :count-exclude-others)
                                 (plist-get entry :count-exclude-others)
                               t))
             (match-pattern (cond
                             ((eq type 'search-simple) (or count-pattern-simple pattern))
                             ((eq type 'search-lambda) (or count-pattern-lambda pattern))
                             (t pattern)))
             ;; Compile the predicate of the entry beforehand
             (entry-pred (when match-pattern
                           (if (functionp match-pattern)
                               match-pattern
                             (altodo--compile-simple-pattern match-pattern))))
             ;; Predicate for the count under a combined filter
             (effective-predicate
              (cond
               ;; No combined-predicate: ENTRY-PRED only
               ((not combined-predicate) entry-pred)
               ;; No entry-pred: COMBINED-PREDICATE only
               ((not entry-pred) combined-predicate)
               ;; OR mode: ignore COMBINED-PREDICATE (the count of the entry alone)
               ((eq combine-mode 'or) entry-pred)
               ;; AND mode or default: the entry AND the combined predicate
               (t
                (lambda ()
                  (and (funcall entry-pred)
                       (funcall combined-predicate)))))))
        (if (null match-pattern)
            0
          (progn
            (altodo--count-matching-lines effective-predicate exclude-others source-buffer)))))))

(defun altodo--count-matching-lines (pattern &optional exclude-others source-buffer)
  "Count lines matching PATTERN in SOURCE-BUFFER.
PATTERN can be a DSL string or a lambda function.
If EXCLUDE-OTHERS is t (default), count only task lines.
If EXCLUDE-OTHERS is nil, count all matching lines.
SOURCE-BUFFER defaults to current buffer if not specified."
  (let ((count 0)
        (predicate (if (functionp pattern)
                       pattern
                     (altodo--compile-simple-pattern pattern)))
        (buf (or source-buffer (current-buffer))))
    (with-current-buffer buf
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (when (and (funcall predicate)
                     (or (not exclude-others)
                         (altodo--task-p)))
            (setq count (1+ count)))
          (forward-line 1))))
    count))

(defun altodo--count-format-p (entry)
  "Return non-nil if `%n' of the filter ENTRY is replaced with the count.
:count-format is t when ENTRY does not have it."
  (if (plist-member entry :count-format)
      (plist-get entry :count-format)
    t))

(defun altodo--count-face (entry count)
  "Return the face of the number COUNT of the filter ENTRY, or nil.
:count-face-rules wins over :face-count."
  (or (when (plist-get entry :count-face-rules)
        (altodo--evaluate-face-rules (plist-get entry :count-face-rules) count))
      (plist-get entry :face-count)))

(defun altodo--format-sidebar-title (pattern-spec &optional source-buffer combined-predicate combine-mode)
  "Generate :title from PATTERN-SPEC.
Replace %n with match count unless :count-format is nil.
Apply :face-count or :count-face-rules to the count if specified.
SOURCE-BUFFER is the main altodo buffer for counting matches.
COMBINED-PREDICATE is the combined predicate for dynamic count calculation.
COMBINE-MODE is \\='and or \\='or, used to determine whether to apply
combined-predicate.
Returns formatted title string."
  (let ((title (plist-get pattern-spec :title)))
    (if (not (and (stringp title)
                  (altodo--count-format-p pattern-spec)
                  (string-match "%n" title)))
        title
      (let* ((count (altodo--get-entry-count pattern-spec source-buffer combined-predicate combine-mode))
             (count-str (if count (number-to-string count) "?"))
             (resolved-face (altodo-sidebar--resolve-face
                             (altodo--count-face pattern-spec count))))
        (when resolved-face
          (setq count-str (propertize count-str 'face resolved-face)))
        (replace-regexp-in-string "%n" count-str title t t)))))

;;; Strikethrough Matcher

(defun altodo-sidebar-make-config (&optional source-buffer)
  "Create sidebar config for altodo.
Reads patterns from .altodo-locals.el and customization variables.
Returns config plist ready for altodo-sidebar--display.
SOURCE-BUFFER is the main altodo buffer for counting matches."
  (let* ((src (or source-buffer (current-buffer)))
         (sidebar-buf (altodo-sidebar--get-or-create-buffer src))
         (patterns (or (altodo--get-filter-patterns)
                       altodo-default-filter-patterns)))
    (list :name (buffer-name sidebar-buf)
          :position (or (altodo--get-locals-value 'altodo-sidebar-position)
                        altodo-sidebar-position)
          :width (or (altodo--get-locals-value 'altodo-sidebar-size)
                     altodo-sidebar-size)
          :dedicated t
          :indent (or (altodo--get-locals-value 'altodo-sidebar-indent)
                      altodo-sidebar-indent)
          :source-buffer src
          :entries patterns)))

(defun altodo-sidebar--setup-sidebar-window (sidebar-win source-buffer)
  "Setup SIDEBAR-WIN with SOURCE-BUFFER context.
Disables `tooltip-mode', sets source buffer, and positions cursor."
  (with-selected-window sidebar-win
    (setq-local altodo-sidebar--source-buffer source-buffer)
    (when (fboundp 'tooltip-mode)
      (setq-local tooltip-mode nil))
    (goto-char (point-min))
    (recenter 0)))

(defun altodo-sidebar-show ()
  "Display altodo sidebar.
Creates sidebar buffer with filter patterns from .altodo-locals.el."
  (interactive)
  (altodo--register-sidebar-faces)
  (let ((source-buffer (current-buffer)))
    (let ((sidebar-win (altodo-sidebar--display (altodo-sidebar-make-config))))
      (when sidebar-win
        (altodo-sidebar--setup-sidebar-window sidebar-win source-buffer)
        ;; Initialize modeline with default mode
        (let ((sidebar-buf (altodo-sidebar--get-buffer source-buffer)))
          (when sidebar-buf
            (with-current-buffer sidebar-buf
              (altodo--update-sidebar-modeline))))))))

(defun altodo--get-display-context-option (entry)
  "Return the :display-context of filter ENTRY.
The value is `all', `heading-only', `parents', or `none'.  It defaults to
`heading-only'."
  (let ((value (if (plist-member entry :display-context)
                   (plist-get entry :display-context)
                 'heading-only)))
    (cond
     ((memq value '(all heading-only parents none)) value)
     ((null value) 'heading-only)
     (t
      ;; A quoted symbol in a configuration file, such as 'all, is the list
      ;; (quote all) after it is read.
      (altodo--report-once
       (list :display-context value)
       "altodo: ignored the invalid :display-context %S (use all, heading-only, parents or none)"
       value)
      'heading-only))))

(defun altodo-sidebar--jump-to-heading (entry source-buffer)
  "Move point to the heading of the `heading-jump' ENTRY in SOURCE-BUFFER.
Select the window of SOURCE-BUFFER and put the heading near its top.
When a filter hides the heading line, clear the filter first."
  (let* ((marker (plist-get entry :marker))
         ;; Clearing the filter redraws the sidebar, which releases MARKER.
         (position (and (markerp marker)
                        (eq (marker-buffer marker) source-buffer)
                        (marker-position marker))))
    (if (not (and position
                  (with-current-buffer source-buffer
                    (save-excursion
                      (goto-char position)
                      (altodo--heading-level)))))
        (message "The heading no longer exists.  Refresh the sidebar")
      (with-current-buffer source-buffer
        (when (seq-some (lambda (overlay)
                          (and (eq (overlay-get overlay 'category)
                                   'altodo-filter)
                               (overlay-get overlay 'invisible)))
                        (overlays-at position))
          (altodo-filter-clear)))
      (select-window (or (get-buffer-window source-buffer)
                         (display-buffer source-buffer)))
      (goto-char position)
      (recenter 0))))

(defun altodo-sidebar--apply-filter (button)
  "Apply filter from BUTTON.
Extracts pattern from button and applies filter to altodo buffer."
  (let* ((entry (button-get button 'sidebar-entry))
         (pattern (plist-get entry :pattern))
         (type (plist-get entry :type))
         (command (plist-get entry :command))
         (source-buffer altodo-sidebar--source-buffer)
         ;; Without :multiline-comment, :display-context decides.
         (show-multiline (if (plist-member entry :multiline-comment)
                             (plist-get entry :multiline-comment)
                           'auto)))

    (if (not (and source-buffer (buffer-live-p source-buffer)))
        (message "Error: No valid source buffer")

      ;; The jump must stay: `save-window-excursion' would undo it.
      (if (eq type 'heading-jump)
          (altodo-sidebar--jump-to-heading entry source-buffer)
        ;; Save window configuration to prevent scrolling
        (save-window-excursion
          (cond
           ;; Group header or separator - do nothing
           ((memq type '(group-header separator)))

           ;; Code from .altodo-locals.el that is not permitted to run
           ((not (altodo--entry-code-permitted-p entry t)))

           ;; Command - execute command in source buffer
           ((eq type 'command)
            (when command
              (with-current-buffer source-buffer
                (call-interactively command))))

           ;; Search - apply the pattern or the predicate to the source buffer
           ((and pattern (memq type '(search-simple search-lambda)))
            (altodo-sidebar--set-selection (list entry) 'single)
            (with-current-buffer source-buffer
              (altodo--filter-lines (altodo--compile-filter-predicate entry)
                                    show-multiline
                                    (altodo--get-display-context-option entry)))
            (altodo-sidebar-refresh)
            (altodo--update-sidebar-modeline))

           ;; No pattern or unknown type
           (t
            (message "No action for type=%s pattern=%s" type pattern))))
        ;; Outside `save-window-excursion', which would restore the focus.
        (when (and altodo-sidebar-focus-after-activation
                   (memq type '(search-simple search-lambda)))
          (altodo-sidebar--select-source-window source-buffer))))))

(defun altodo-sidebar--select-source-window (source-buffer)
  "Select the window of SOURCE-BUFFER, if the buffer is shown."
  (let ((window (get-buffer-window source-buffer)))
    (when window
      (select-window window))))


(defun altodo-sidebar-hide ()
  "Hide altodo sidebar."
  (interactive)
  (let ((buf (altodo--get-sidebar-buffer)))
    (when buf
      (delete-windows-on buf))))

(defun altodo-sidebar-toggle ()
  "Toggle altodo sidebar visibility."
  (interactive)
  (let ((buf (altodo--get-sidebar-buffer)))
    (if (and buf (get-buffer-window buf))
        (altodo-sidebar-hide)
      (altodo-sidebar-show))))

(defun altodo-sidebar-refresh ()
  "Refresh altodo sidebar."
  (interactive)
  (let ((buf (if altodo-sidebar--source-buffer
                 (current-buffer)
               (altodo--get-sidebar-buffer))))
    (when buf
      (with-current-buffer buf
        (let ((source-buf altodo-sidebar--source-buffer)
              (cursor-pos (point)))
          ;; Run `altodo-sidebar-make-config' in the source buffer
          (let ((config (with-current-buffer source-buf
                          (altodo-sidebar-make-config))))
            (altodo-sidebar--render buf config)
            ;; Restore cursor position
            (goto-char (min cursor-pos (point-max)))))))))

;;; Multiple Filter Selection Functions

(defun altodo-sidebar--toggle-filter-selection (entry)
  "Toggle ENTRY in multiple selection mode.
Add or remove ENTRY from altodo-sidebar--selected-filters.
If no filters are selected after removal, clear the filter.
A click on an entry is not part of a multiple selection: the first entry
chosen after a click starts a new selection.
Only an entry of type `search-simple' or `search-lambda' can be selected."
  (unless (memq (plist-get entry :type) '(search-simple search-lambda))
    (message "Only a filter entry can be selected"))
  (when (and (memq (plist-get entry :type) '(search-simple search-lambda))
             (or (altodo--with-sidebar-buffer
                  (lambda () (member entry altodo-sidebar--selected-filters)))
                 (altodo--entry-code-permitted-p entry t)))
    (altodo--with-sidebar-buffer
     (lambda ()
       (let* ((cursor-pos (point))
              (current (unless (eq altodo-sidebar--selection-mode 'single)
                         altodo-sidebar--selected-filters))
              (selected (if (member entry current)
                            (delete entry (copy-sequence current))
                          (cons entry current)))
              (source-buf altodo-sidebar--source-buffer))
         (if (null selected)
             ;; Nothing is selected: clear the filter and the selection.
             (when (and source-buf (buffer-live-p source-buf))
               (with-current-buffer source-buf
                 (altodo-filter-clear)))
           (altodo-sidebar--set-selection selected 'multiple)
           (altodo-sidebar--apply-combined-filter)
           ;; Refresh sidebar to update faces
           (altodo-sidebar-refresh)
           (altodo--update-sidebar-modeline))
         (goto-char (min cursor-pos (point-max))))))))

(defun altodo-sidebar--apply-combined-filter ()
  "Apply combined filter from altodo-sidebar--selected-filters.
Combines predicates using altodo-sidebar--combine-mode."
  (let ((source-buf altodo-sidebar--source-buffer)
        (selected-filters altodo-sidebar--selected-filters)
        (combine-mode altodo-sidebar--combine-mode))
    (unless (and source-buf (buffer-live-p source-buf))
      (message "Error: No valid source buffer"))

    (when (and source-buf (buffer-live-p source-buf))
      (with-current-buffer source-buf
        ;; Compile predicates from selected filters using helper
        (let* ((predicates (mapcar #'altodo--compile-filter-predicate selected-filters))
               (combined-predicate (altodo--combine-predicates predicates combine-mode)))

          ;; Keep the predicate for the counts of the next drawing.
          (altodo--with-sidebar-buffer
           (lambda ()
             (altodo-sidebar--set-selection selected-filters
                                            altodo-sidebar--selection-mode
                                            combined-predicate)))

          ;; Apply combined filter
          (altodo--filter-lines combined-predicate 'auto 'heading-only))))))

(defun altodo-sidebar-toggle-selection ()
  "Toggle multiple selection for filter at point.
Keyboard shortcut: s
Works anywhere on the line containing a filter."
  (interactive)
  (let ((button (or (button-at (point))
                    (button-at (line-beginning-position))
                    (button-at (1- (line-end-position))))))
    (if (not button)
        (message "No filter on this line")
      (let ((entry (button-get button 'sidebar-entry)))
        (if entry
            (altodo-sidebar--toggle-filter-selection entry)
          (message "No filter entry at point"))))))

(defun altodo-sidebar-set-and-mode ()
  "Set AND mode for multiple filter combination.
Command: `altodo-sidebar-set-and-mode'"
  (interactive)
  (altodo--with-sidebar-buffer
   (lambda ()
     (setq altodo-sidebar--combine-mode 'and)
     (when (altodo-sidebar--multiple-p)
       (altodo-sidebar--apply-combined-filter)
       (altodo-sidebar-refresh))
     (altodo--update-sidebar-modeline))))

(defun altodo-sidebar-set-or-mode ()
  "Set OR mode for multiple filter combination.
Command: `altodo-sidebar-set-or-mode'"
  (interactive)
  (altodo--with-sidebar-buffer
   (lambda ()
     (setq altodo-sidebar--combine-mode 'or)
     (when (altodo-sidebar--multiple-p)
       (altodo-sidebar--apply-combined-filter)
       (altodo-sidebar-refresh))
     (altodo--update-sidebar-modeline))))

(defun altodo-sidebar-toggle-combine-mode ()
  "Toggle AND/OR mode for multiple filter combination.
Command: `altodo-sidebar-toggle-combine-mode'"
  (interactive)
  (altodo--with-sidebar-buffer
   (lambda ()
     (if (not (altodo-sidebar--multiple-p))
         (message "No filters selected")
       (setq altodo-sidebar--combine-mode
             (if (eq altodo-sidebar--combine-mode 'and) 'or 'and))
       (altodo-sidebar--apply-combined-filter)
       (altodo-sidebar-refresh)))))


(defun altodo-sidebar-mouse-toggle-selection (event)
  "Toggle multiple selection via mouse EVENT.
Control and the left mouse button toggle the selection.
Command: `altodo-sidebar-mouse-toggle-selection'"
  (interactive "e")

  (let* ((pos (posn-point (event-start event)))
         (button (button-at pos)))
    (if (not button)
        (message "No filter at point")
      (let ((entry (button-get button 'sidebar-entry)))
        (if entry
            (altodo-sidebar--toggle-filter-selection entry)
          (message "No filter entry at point"))))))


(provide 'altodo)

;;; altodo.el ends here
