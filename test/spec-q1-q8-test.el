;;; spec-q1-q8-test.el --- Tests for Q1-Q8 unified specification and optimizations  -*- lexical-binding: t; -*-

;;; Commentary:
;; Tests covering Q1-Q8 specification alignment and move-all batch write
;; optimization in altodo.el:
;;   Q1: strict task/comment line matching (lowercase, space-only indent, space/EOL)
;;   Q2: multi-line comment exclusion of `///' and fenced code block continuation
;;   Q3: strict trailing whitespace for tags and inline code exclusion in filters
;;   Q4: filter inline elements (tags, persons, dates) restricted to task/`///' lines
;;   Q5: move-done heading hierarchy path, Setext normalization, code-block exclusion,
;;       and single-write batch move optimization
;;   Q6: `#done' offset ISO 8601 conversion to local calendar date
;;   Q7: compile-time errors for multi-arg `not:' and reversed `between'
;;   Q8: `priority:SPEC', `done-date:CONDITION', and parenthesized logical expressions

;;; Code:

(require 'ert)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'altodo-test-helper)

(defun spec-q1-q8--matches (text pattern)
  "Return 1-based line numbers of TEXT matching DSL PATTERN."
  (altodo-test-with-buffer text
    (let ((pred (altodo--compile-simple-pattern pattern))
          lines)
      (while (not (eobp))
        (when (funcall pred)
          (push (line-number-at-pos) lines))
        (forward-line 1))
      (nreverse lines))))

(defun spec-q1-q8--compile-error (pattern)
  "Return compile error message for DSL PATTERN, or nil if valid."
  (condition-case err
      (let ((normalized (altodo--normalize-pattern pattern)))
        (unless (altodo--validate-pattern normalized)
          (error "Invalid pattern structure"))
        (altodo--compile-normalized-pattern normalized)
        nil)
    (error (error-message-string err))))

(defun spec-q1-q8--read (file)
  "Return contents of FILE as a string."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

;;; Q1: strict task and comment line rules

(ert-deftest spec-q1-strict-task-and-comment-lines ()
  "Only lowercase 5 states with trailing space/EOL and space indent are tasks."
  (let ((text (concat "[ ] open\n"              ; 1: task (open)
                      "[ ]\n"                  ; 2: task (empty open)
                      "[x] done\n"             ; 3: task (done)
                      "[] empty bracket\n"     ; 4: not task
                      "[ ]nospace\n"           ; 5: not task
                      "[x](https://a.test)\n"  ; 6: markdown link, not task
                      "[X] uppercase done\n"   ; 7: not task
                      "[W] uppercase wait\n"   ; 8: not task
                      "\t[ ] tab task\n"       ; 9: tab indent, not task
                      "    /// space note\n"   ; 10: comment
                      "\t/// tab note\n")))    ; 11: tab indent, not comment
    (should (equal (spec-q1-q8--matches text "task") '(1 2 3)))
    (should (equal (spec-q1-q8--matches text "open") '(1 2)))
    (should (equal (spec-q1-q8--matches text "done") '(3)))
    (should (equal (spec-q1-q8--matches text "waiting") nil))
    (should (equal (spec-q1-q8--matches text "comment") '(10)))))

;;; Q2: multi-line comment fenced code block continuation

(ert-deftest spec-q2-multiline-comment-fenced-code-block ()
  "Fenced code block in a multi-line comment continues across +8 lines and blank lines."
  (let ((text (concat "[ ] parent task\n"           ; 1: task
                      "    intro line\n"           ; 2: multiline comment
                      "    ```python\n"            ; 3: comment fence open
                      "    def f():\n"             ; 4: comment fence body
                      "        return '[ ] fake'\n" ; 5: +8 indent inside fence
                      "\n"                         ; 6: 0-char blank inside fence
                      "    [ ] not a task\n"       ; 7: state mark inside fence
                      "    ```\n"                  ; 8: comment fence close
                      "    after fence\n"          ; 9: comment continues
                      "    /// child note\n"       ; 10: detached /// comment
                      "    [ ] real child\n")))    ; 11: real child task
    (should (equal (spec-q1-q8--matches text "multiline-comment")
                   '(2 3 4 5 6 7 8 9)))
    (should (equal (spec-q1-q8--matches text "task") '(1 11)))
    (should (equal (spec-q1-q8--matches text "comment") '(10)))))

(ert-deftest spec-q2-move-done-preserves-fenced-comment ()
  "Moving a done task carries its entire multi-line fenced code block."
  (altodo-test-with-temp-dir dir
    (let* ((file (expand-file-name "todo.altodo" dir))
           (done-file (expand-file-name "todo_done.altodo" dir))
           (text (concat "# Work\n"
                         "[x] finished\n"
                         "    ```python\n"
                         "    def f():\n"
                         "        return 1\n"
                         "\n"
                         "    ```\n"
                         "    tail comment\n"
                         "[ ] remaining\n")))
      (with-temp-file file (insert text))
      (let ((buf (find-file-noselect file)))
        (unwind-protect
            (with-current-buffer buf
              (altodo-mode)
              (goto-char (point-min))
              (forward-line 1)
              (altodo-move-done-tasks-at-point)
              (should (equal (buffer-string) "# Work\n[ ] remaining\n"))
              (let ((moved (spec-q1-q8--read done-file)))
                (should (string-match-p "return 1" moved))
                (should (string-match-p "tail comment" moved))))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf))))))

;;; Q3: strict tag boundary and inline code exclusion in filters

(ert-deftest spec-q3-tag-trailing-boundary-and-inline-code ()
  "Tags need trailing whitespace/EOL; inline code spans are ignored in filters."
  (let ((text (concat "[ ] valid #work\n"                                ; 1
                      "[ ] comma #work, end\n"                          ; 2
                      "[ ] quote-junk #k:\"a b\"xyz end\n"              ; 3
                      "[ ] quote-ok #k:\"a b\" end\n"                   ; 4
                      "[ ] in-code `a #work @bob -> 2026-05-01 b`\n"    ; 5
                      "[ ] double-tick `` a ` #work ` b `` #real\n"     ; 6
                      "[ ] unclosed ` tick #work\n"                     ; 7
                      "[ ] in-code-done `x #done:2026-05-01 y`\n"       ; 8
                      "[ ] trailing-tick #real `\n")))                  ; 9
    (should (equal (spec-q1-q8--matches text "tag:work") '(1 7)))
    (should (equal (spec-q1-q8--matches text "tag:real") '(6 9)))
    (should (equal (spec-q1-q8--matches text "tag-value:k a b") '(4)))
    (should (equal (spec-q1-q8--matches text "person:bob") nil))
    (should (equal (spec-q1-q8--matches text "due-date:2026-05-01") nil))
    (should (equal (spec-q1-q8--matches text "done-date:2026-05-01") nil))))

;;; Q4: heading inline elements excluded from filters

(ert-deftest spec-q4-heading-inline-elements-excluded-from-filters ()
  "Tags, persons, and dates in headings do not match filter predicates."
  (let ((text (concat "## Q4 #rel @alice 2026-05-01 -> 2026-05-10\n"
                      "[ ] task #rel @alice 2026-05-01 -> 2026-05-10\n"
                      "/// note #rel @alice 2026-05-01 -> 2026-05-10\n")))
    (should (equal (spec-q1-q8--matches text "tag:rel") '(2 3)))
    (should (equal (spec-q1-q8--matches text "person:alice") '(2 3)))
    (should (equal (spec-q1-q8--matches text "start-date:2026-05-01") '(2 3)))
    (should (equal (spec-q1-q8--matches text "due-date:2026-05-10") '(2 3)))))

;;; Q5: move-done heading hierarchy, Setext, code-block exclusion, batch write

(ert-deftest spec-q5-move-done-ignores-codeblock-heading-and-handles-setext ()
  "Code-block `# comment' is ignored and Setext headings normalize to ATX."
  (altodo-test-with-temp-dir dir
    (let* ((file (expand-file-name "todo.altodo" dir))
           (done-file (expand-file-name "todo_done.altodo" dir))
           (text (concat "Ops\n"
                         "===\n"
                         "```bash\n"
                         "# fake comment heading\n"
                         "echo ok\n"
                         "```\n"
                         "[x] ops task\n")))
      (with-temp-file file (insert text))
      (let ((buf (find-file-noselect file)))
        (unwind-protect
            (with-current-buffer buf
              (altodo-mode)
              (altodo-move-all-done-tasks)
              (let ((moved (spec-q1-q8--read done-file)))
                (should (string-match-p "^# Ops$" moved))
                (should-not (string-match-p "fake comment heading" moved))
                (should (string-match-p "\\[x\\] ops task" moved))))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf))))))

(ert-deftest spec-q5-move-done-preserves-heading-hierarchy-and-batches-writes ()
  "Same-named subheadings under different parents stay separated; batch writes once."
  (altodo-test-with-temp-dir dir
    (let* ((file (expand-file-name "todo.altodo" dir))
           (done-file (expand-file-name "todo_done.altodo" dir))
           (text (concat "# Project A\n"
                         "## Tasks\n"
                         "[x] a1\n"
                         "[ ] a2\n"
                         "# Project B\n"
                         "## Tasks\n"
                         "[x] b1\n"
                         "[~] b2\n"))
           (write-calls 0))
      (with-temp-file file (insert text))
      (let ((buf (find-file-noselect file)))
        (unwind-protect
            (with-current-buffer buf
              (altodo-mode)
              (cl-letf* ((orig (symbol-function 'altodo--write-file-atomically))
                         ((symbol-function 'altodo--write-file-atomically)
                          (lambda (f) (cl-incf write-calls) (funcall orig f))))
                (altodo-move-all-done-tasks))
              (should (= write-calls 1))
              (let ((moved (spec-q1-q8--read done-file)))
                (should (string-match-p "# Project A\n+## Tasks\n+\\[x\\] a1" moved))
                (should (string-match-p "# Project B\n+## Tasks\n+\\[x\\] b1\n\\[~\\] b2"
                                        moved))))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf))))))

(ert-deftest spec-q5-duplicate-heading-uses-first-match ()
  "When the done file has duplicate headings, insertion targets the first match."
  (with-temp-buffer
    (insert "# Dup\n\n[x] first\n\n# Dup\n\n[x] second\n")
    (altodo--insert-done-entry-at-path '((1 . "Dup")) "[x] added" nil)
    (let ((text (buffer-string)))
      (should (string-match-p "\\[x\\] first\n+\\[x\\] added\n+# Dup\n+\\[x\\] second"
                              text)))))

;;; Q6: #done offset ISO 8601 local timezone conversion

(ert-deftest spec-q6-done-tag-offset-iso8601-local-tz ()
  "Offset ISO 8601 `#done' timestamps convert to local calendar dates."
  (let ((old-tz (current-time-zone)))
    (unwind-protect
        (progn
          (set-time-zone-rule "Asia/Tokyo")
          ;; 2026-10-01T23:00:00Z is 2026-10-02 08:00:00 JST.
          (altodo-test-with-today 2026 10 3
            (altodo-test-with-buffer
                (concat "[x] utc late #done:2026-10-01T23:00:00Z\n"
                        "[x] plain #done:2026-10-01\n"
                        "[x] naive #done:2026-10-01T14:30:00\n"
                        "[x] bad-naive #done:2026-02-30T14:30:00\n"
                        "[x] bad #done:2026-02-30T10:00:00Z\n")
              (should (= (altodo--done-tag-days-ago) 1))
              (should (equal (altodo--line-done-date-value) "2026-10-02"))
              (forward-line 1)
              (should (= (altodo--done-tag-days-ago) 2))
              (should (equal (altodo--line-done-date-value) "2026-10-01"))
              (forward-line 1)
              (should (= (altodo--done-tag-days-ago) 2))
              (should (equal (altodo--line-done-date-value) "2026-10-01"))
              (forward-line 1)
              (should-not (altodo--done-tag-days-ago))
              (forward-line 1)
              (should-not (altodo--done-tag-days-ago)))))
      (set-time-zone-rule (cadr old-tz)))))

;;; Q7: compile-time errors for invalid not: and reversed between

(ert-deftest spec-q7-dsl-compile-errors ()
  "Multi-operand `not:' and reversed `between:START:END' signal errors."
  (should (spec-q1-q8--compile-error "not:open,done"))
  (should (spec-q1-q8--compile-error "due-date:between:2026-12-31:2026-01-01"))
  (should (spec-q1-q8--compile-error "start-date:between:2026-06-02:2026-06-01"))
  (should (spec-q1-q8--compile-error "done-date:between:2026-06-02:2026-06-01"))
  ;; Same start and end date is valid.
  (should-not (spec-q1-q8--compile-error "due-date:between:2026-06-01:2026-06-01")))

;;; Q8: priority:SPEC, done-date:CONDITION, parenthesized logical expressions

(ert-deftest spec-q8-priority-level-filter ()
  "`priority:SPEC' filters by exact or compared priority level 1-3."
  (let ((text (concat "[ ] none\n"            ; 1
                      "[ ] ! p1\n"           ; 2
                      "[ ] !! p2\n"          ; 3
                      "[ ] + !!! p3\n"       ; 4
                      "/// !! note p2\n")))  ; 5
    (should (equal (spec-q1-q8--matches text "priority") '(2 3 4 5)))
    (should (equal (spec-q1-q8--matches (concat text "/// + star note\n") "star") '(4 6)))
    (should (equal (spec-q1-q8--matches text "priority:1") '(2)))
    (should (equal (spec-q1-q8--matches text "priority:2") '(3 5)))
    (should (equal (spec-q1-q8--matches text "priority:>=2") '(3 4 5)))
    (should (equal (spec-q1-q8--matches text "priority:<=2") '(2 3 5)))
    (should (equal (spec-q1-q8--matches text "priority:<3") '(2 3 5)))
    (should (equal (spec-q1-q8--matches text "priority:>1") '(3 4 5)))
    (should (equal (spec-q1-q8--matches text "priority:=3") '(4)))
    (should (spec-q1-q8--compile-error "priority:0"))
    (should (spec-q1-q8--compile-error "priority:4"))
    (should (spec-q1-q8--compile-error "priority:!=2"))))

(ert-deftest spec-q8-done-date-filter ()
  "`done-date:CONDITION' filters tasks by `#done' resolved local calendar date."
  (altodo-test-with-today 2026 10 10
    (let ((text (concat "[x] today #done:2026-10-10\n"
                        "[x] past #done:2026-10-05\n"
                        "[ ] no done tag\n")))
      (should (equal (spec-q1-q8--matches text "done-date:today") '(1)))
      (should (equal (spec-q1-q8--matches text "done-date:passed") '(2)))
      (should (equal (spec-q1-q8--matches text "done-date:between:2026-10-01:2026-10-10")
                     '(1 2))))))

(ert-deftest spec-q8-parenthesized-logical-expressions ()
  "Parenthesized logical expressions support nesting, precedence, and quotes."
  (let ((text (concat "[ ] !! alpha, beta #owner:\"john doe\"\n"  ; 1
                      "[@] + gamma\n"                             ; 2
                      "[x] done item #hold\n"                     ; 3
                      "[ ] plain and simple\n")))                 ; 4
    ;; Precedence: not > and > or.
    (should (equal (spec-q1-q8--matches text "done or open and priority")
                   '(1 3)))
    ;; Deep nesting with parentheses.
    (should (equal (spec-q1-q8--matches
                    text
                    "((open or progress) and (priority:>=2 or star)) and not tag:hold")
                   '(1 2)))
    ;; Quoted arguments containing commas, spaces, and escapes.
    (should (equal (spec-q1-q8--matches text "text:\"alpha, beta\" and open")
                   '(1)))
    (should (equal (spec-q1-q8--matches text "tag-value:\"owner john doe\" and open")
                   '(1)))
    (should (equal (spec-q1-q8--matches "[ ] say \"hi\"\n[ ] bye\n"
                                        "text:\"say \\\"hi\\\"\" and open")
                   '(1)))
    ;; Legacy unquoted single patterns with spaces still work.
    (should (equal (spec-q1-q8--matches text "text:plain and simple") '(4)))
    (should (equal (spec-q1-q8--matches text "tag-value:owner john doe") '(1)))
    (should (equal (spec-q1-q8--matches "[ ] \"unclosed\n" "text:\"unclosed") '(1)))
    ;; Syntax errors and depth limit (>64).
    (should (string-match-p "Invalid pattern" (or (spec-q1-q8--compile-error "text:") "")))
    (should (string-match-p "Missing closing parenthesis"
                            (or (spec-q1-q8--compile-error "(open and priority") "")))
    (should (string-match-p "Unexpected"
                            (or (spec-q1-q8--compile-error "open)") "")))
    (should (string-match-p "Unterminated quoted string"
                            (or (spec-q1-q8--compile-error "open and text:\"unterminated") "")))
    (should (string-match-p "Unterminated quoted string"
                            (or (spec-q1-q8--compile-error "(text:\"unterminated)") "")))
    (should (string-match-p "Unterminated escape"
                            (or (spec-q1-q8--compile-error "(text:\"dangling\\") "")))
    (should (string-match-p "Unexpected token"
                            (or (spec-q1-q8--compile-error "()") "")))
    (let ((ok-not (concat (apply #'concat (make-list 64 "not ")) "open"))
          (too-deep-not (concat (apply #'concat (make-list 65 "not ")) "open"))
          (too-deep (concat (make-string 65 ?\() "open" (make-string 65 ?\)))))
      (should-not (spec-q1-q8--compile-error ok-not))
      (should (spec-q1-q8--compile-error too-deep-not))
      (should (spec-q1-q8--compile-error too-deep)))))

(provide 'spec-q1-q8-test)
;;; spec-q1-q8-test.el ends here
