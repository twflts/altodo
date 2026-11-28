;;; sync-common-spec-test.el --- Tests for common spec items synced from altodo.py  -*- lexical-binding: t; -*-

;;; Commentary:
;; Tests for the 8 common specification items synced from python/altodo.py:
;;   #1  Unclosed fenced code block inside a multi-line comment
;;   #2  Headless task insertion before the first heading in done files
;;   #8  O(L) `altodo--mask-inline-code' with backslash escape handling
;;   #9  YAML front matter exclusion and 0-3 space indented ATX headings
;;   #11 `recent:N' date condition for due-date, start-date, and done-date
;;   #13 `altodo-move-include-cancelled-without-done' option
;;   #17 `:display-context parents' showing ancestor tasks
;;   #19 `#done' ISO 8601 `+/-HH' offset and arbitrary fractional seconds

;;; Code:

(require 'ert)
(require 'cl-lib)
(add-to-list 'load-path (file-name-directory (or load-file-name buffer-file-name)))
(require 'altodo-test-helper)

(defun sync-spec--matches (text pattern)
  "Return 1-based line numbers of TEXT matching DSL PATTERN."
  (altodo-test-with-buffer text
    (let ((pred (altodo--compile-simple-pattern pattern))
          lines)
      (while (not (eobp))
        (when (funcall pred)
          (push (line-number-at-pos) lines))
        (forward-line 1))
      (nreverse lines))))

(defun sync-spec--read (file)
  "Return contents of FILE as a string."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

;;; #1: Unclosed comment code fence protection

(ert-deftest sync-spec-unclosed-comment-fence-protects-following-lines ()
  "An unclosed fence inside a multi-line comment does not swallow later lines."
  (let ((text (concat "# Top\n"                          ; 1
                      "[x] done task #done:2026-01-01\n" ; 2
                      "    ```python\n"                  ; 3: unclosed fence
                      "    code never closed\n"          ; 4
                      "\n"                               ; 5: blank ends comment
                      "# Important\n"                    ; 6: still heading
                      "[ ] open task\n")))               ; 7: still open task
    (should (equal (sync-spec--matches text "heading") '(1 6)))
    (should (equal (sync-spec--matches text "open") '(7)))
    (should (equal (sync-spec--matches text "multiline-comment") '(3 4))))
  ;; Non-closing candidates (info string, too short, wrong char) do not close.
  (let ((text (concat "[x] done\n"          ; 1
                      "    ````\n"          ; 2: unclosed 4-tick fence
                      "    ````notclose\n"  ; 3: has info string
                      "    ```\n"           ; 4: shorter than 4
                      "    ~~~~\n"          ; 5: different char
                      "\n"                  ; 6
                      "[ ] open after\n"))) ; 7
    (should (equal (sync-spec--matches text "open") '(7))))
  ;; Direct boundary check on `altodo--has-matching-comment-fence-close-p'.
  (let ((idx (make-hash-table :test 'equal)))
    (puthash (cons 4 ?`) (list (cons 10 3) (cons 30 4)) idx)
    (should-not (altodo--has-matching-comment-fence-close-p idx 10 4 ?` 5))
    (should (altodo--has-matching-comment-fence-close-p idx 10 4 ?` 4))
    (should-not (altodo--has-matching-comment-fence-close-p idx 30 4 ?` 4))
    (should-not (altodo--has-matching-comment-fence-close-p idx 10 4 ?~ 3)))
  ;; Moving done task stops at the blank line and preserves open task.
  (altodo-test-with-temp-dir dir
    (let* ((file (expand-file-name "todo.altodo" dir))
           (done-file (expand-file-name "todo_done.altodo" dir))
           (text (concat "# Top\n"
                         "[x] done task\n"
                         "    ```python\n"
                         "    body\n"
                         "\n"
                         "# Important\n"
                         "[ ] keep me\n")))
      (with-temp-file file (insert text))
      (let ((buf (find-file-noselect file)))
        (unwind-protect
            (with-current-buffer buf
              (altodo-mode)
              (altodo-move-all-done-tasks)
              (should (string-match-p "# Important" (buffer-string)))
              (should (string-match-p "\\[ \\] keep me" (buffer-string)))
              (should-not (string-match-p "keep me" (sync-spec--read done-file))))
          (with-current-buffer buf (set-buffer-modified-p nil))
          (kill-buffer buf))))))

;;; #2: Headless task insertion before the first heading in done files

(ert-deftest sync-spec-headless-done-insertion-before-first-heading ()
  "Headless tasks go before the first heading (and after YAML front matter)."
  ;; Existing done file with heading: insert before first heading with blank line.
  (with-temp-buffer
    (insert "# Existing\n\n[x] old\n")
    (altodo--insert-done-entry-at-path nil "[x] headless 1" nil)
    (should (equal (buffer-string)
                   "[x] headless 1\n\n# Existing\n\n[x] old\n"))
    ;; Second headless task appends before the blank line without doubling blanks.
    (altodo--insert-done-entry-at-path nil "[x] headless 2" nil)
    (should (equal (buffer-string)
                   "[x] headless 1\n[x] headless 2\n\n# Existing\n\n[x] old\n")))
  ;; Existing done file with YAML front matter + heading.
  (with-temp-buffer
    (insert "---\ntitle: done\n---\n\n# Existing\n[x] old\n")
    (altodo--insert-done-entry-at-path nil "[x] headless" nil)
    (should (equal (buffer-string)
                   "---\ntitle: done\n---\n[x] headless\n\n# Existing\n[x] old\n")))
  ;; Done file with no headings still appends at end.
  (with-temp-buffer
    (insert "[x] first\n")
    (altodo--insert-done-entry-at-path nil "[x] second" nil)
    (should (equal (buffer-string) "[x] first\n[x] second\n"))))

;;; #8: O(L) altodo--mask-inline-code with backslash escape

(ert-deftest sync-spec-mask-inline-code-escapes-and-linear-time ()
  "Backslash escapes prevent opening code spans; many backticks run in O(L)."
  ;; Odd backslashes escape the first backtick; even backslashes do not.
  ;; Index-0 backslash followed by a closing backtick tests the `k >= 0' boundary.
  (should (equal (altodo--mask-inline-code "\\`#real`") "\\`#real`"))
  (should (equal (altodo--mask-inline-code "[ ] \\`a \\`b") "[ ] \\`a \\`b"))
  (should (equal (altodo--mask-inline-code "[ ] \\\\`#code` #real")
                 "[ ] \\\\_______ #real"))
  ;; Escaped first backtick of a double run leaves the second as opener.
  (should (equal (altodo--mask-inline-code "[ ] \\``#code` #real")
                 "[ ] \\`_______ #real"))
  ;; Escaped backtick can still close an earlier open single-tick span.
  (should (equal (altodo--mask-inline-code "[ ] `a\\` #real")
                 "[ ] ____ #real"))
  ;; Multi-tick span ignores shorter inner runs.
  (should (equal (altodo--mask-inline-code "[ ] ``a ` #skip ` b`` #ok")
                 "[ ] _________________ #ok"))
  ;; Unmatched backticks stay untouched.
  (should (equal (altodo--mask-inline-code "[ ] ``` #ok") "[ ] ``` #ok"))
  ;; Linear-time check on thousands of unmatched backtick runs.
  (let* ((chunk (concat "`a``b```c````d"))
         (huge (apply #'concat (make-list 500 chunk)))
         (start (float-time))
         (masked (altodo--mask-inline-code huge))
         (elapsed (- (float-time) start)))
    (should (= (length masked) (length huge)))
    (should (< elapsed 1.0))))

;;; #9: YAML front matter exclusion and 0-3 space indented ATX headings

(ert-deftest sync-spec-yaml-front-matter-and-indented-atx ()
  "YAML front matter is excluded and 0-3 space indented ATX headings work."
  (let ((text (concat "---\n"                  ; 1: front matter open
                      "title: doc\n"           ; 2: NOT Setext heading
                      "[ ] fake task\n"        ; 3: NOT task
                      "---\n"                  ; 4: front matter close
                      "  ## Indented Sub\n"    ; 5: valid 2-space ATX heading
                      "   ### Three Spaces\n"  ; 6: valid 3-space ATX heading
                      "    # Four Spaces\n"    ; 7: NOT heading (4 spaces)
                      "[ ] real task\n")))     ; 8: real task
    (should (equal (sync-spec--matches text "heading") '(5 6)))
    (should (equal (sync-spec--matches text "task") '(8)))
    (altodo-test-with-buffer text
      (let ((tree (altodo--collect-heading-tree))
            (sidebar-headings (altodo--collect-headings t)))
        (should (= (length tree) 2))
        (should (equal (aref (nth 0 tree) 1) "Indented Sub"))
        (should (= (aref (nth 0 tree) 0) 2))
        (should (equal (aref (nth 1 tree) 1) "Three Spaces"))
        (should (= (aref (nth 1 tree) 0) 3))
        (should (equal (mapcar #'car sidebar-headings)
                       '("Indented Sub" "Three Spaces"))))))
  ;; Closing with `...' is also recognized.
  (let ((text "---\ntitle: pandoc\n...\n[ ] after\n"))
    (should (equal (sync-spec--matches text "heading") nil))
    (should (equal (sync-spec--matches text "task") '(4)))))

;;; #11: recent:N date condition

(ert-deftest sync-spec-recent-date-condition ()
  "`recent:N' matches dates from N days ago through today (inclusive)."
  (altodo-test-with-today 2026 10 10
    (let ((text (concat "[x] today #done:2026-10-10\n"       ; 1: 0 days ago
                        "[x] 7 days #done:2026-10-03\n"      ; 2: 7 days ago
                        "[x] 8 days #done:2026-10-02\n"      ; 3: 8 days ago
                        "[x] tomorrow #done:2026-10-11\n"    ; 4: future
                        "[ ] due recent -> 2026-10-08\n"     ; 5: due 2 days ago
                        "[ ] start recent 2026-10-05 ->\n"))) ; 6: start 5 days ago
      (should (equal (sync-spec--matches text "done-date:recent:7") '(1 2)))
      (should (equal (sync-spec--matches text "done-date:recent:0") '(1)))
      (should (equal (sync-spec--matches text "due-date:recent:3") '(5)))
      (should (equal (sync-spec--matches text "start-date:recent:5") '(6)))
      (should (equal (sync-spec--matches text "start-date:recent:4") nil)))
    ;; Direct boundary tests on `altodo--date-matches-condition-p' (2026-10-10 is Saturday).
    (let ((altodo-week-start-day 0))
      (should (altodo--date-matches-condition-p "2026-10-10" 'this-week nil))
      (should (altodo--date-matches-condition-p "2026-10-10" 'this-month nil))
      (should (altodo--date-matches-condition-p "2026-10-31" 'this-month nil))
      (should (altodo--date-matches-condition-p "2026-10-10" '(within 7) nil))
      (should (altodo--date-matches-condition-p "2026-10-17" '(within 7) nil))
      (should (altodo--date-matches-condition-p "2026-10-07" '(past 3) nil)))
    ;; Also check non-zero days-to-week-end (2026-10-08 is Thursday -> Saturday 2026-10-10).
    (altodo-test-with-today 2026 10 8
      (let ((altodo-week-start-day 0))
        (should (altodo--date-matches-condition-p "2026-10-08" 'this-week nil))
        (should (altodo--date-matches-condition-p "2026-10-10" 'this-week nil))))
    (should (altodo--date-matches-condition-p "2026-10-10" '(recent 0) nil))
    (should-not (altodo--date-matches-condition-p "2026-10-09" '(recent 0) nil))
    (should-not (altodo--date-matches-condition-p "2026-10-11" '(recent 7) nil))
    (should (altodo--date-matches-condition-p "2026-10-03" '(recent 7) nil))
    (should-not (altodo--date-matches-condition-p "2026-10-02" '(recent 7) nil))
    ;; Invalid recent specs fail at compile time.
    (should-error (altodo--parse-done-date-condition "recent:-1"))
    (should-error (altodo--parse-done-date-condition "recent:abc"))))

;;; #13: altodo-move-include-cancelled-without-done

(ert-deftest sync-spec-include-cancelled-without-done ()
  "`altodo-move-include-cancelled-without-done' moves `[~]' without `#done'."
  (altodo-test-with-today 2026 10 10
    (let ((text (concat "[~] cancelled no done\n"
                        "[~] cancelled recent #done:2026-10-09\n"
                        "[x] done no done\n"
                        "[x] done old #done:2026-10-01\n")))
      ;; Default nil: only `done old' moves.
      (altodo-test-with-temp-dir dir
        (let* ((file (expand-file-name "todo.altodo" dir))
               (done-file (expand-file-name "todo_done.altodo" dir))
               (altodo-move-after-days 7)
               (altodo-move-include-cancelled-without-done nil))
          (with-temp-file file (insert text))
          (let ((buf (find-file-noselect file)))
            (unwind-protect
                (with-current-buffer buf
                  (altodo-mode)
                  (altodo-move-all-done-tasks)
                  (should (string-match-p "cancelled no done" (buffer-string)))
                  (should (string-match-p "cancelled recent" (buffer-string)))
                  (should (string-match-p "done no done" (buffer-string)))
                  (should-not (string-match-p "done old" (buffer-string)))
                  (should (string-match-p "done old" (sync-spec--read done-file))))
              (with-current-buffer buf (set-buffer-modified-p nil))
              (kill-buffer buf)))))
      ;; Enabled t: `cancelled no done' also moves; recent `[~]' and `[x]' without `#done' stay.
      (altodo-test-with-temp-dir dir
        (let* ((file (expand-file-name "todo.altodo" dir))
               (done-file (expand-file-name "todo_done.altodo" dir))
               (altodo-move-after-days 7)
               (altodo-move-include-cancelled-without-done t))
          (with-temp-file file (insert text))
          (let ((buf (find-file-noselect file)))
            (unwind-protect
                (with-current-buffer buf
                  (altodo-mode)
                  (altodo-move-all-done-tasks)
                  (should-not (string-match-p "cancelled no done" (buffer-string)))
                  (should (string-match-p "cancelled recent" (buffer-string)))
                  (should (string-match-p "done no done" (buffer-string)))
                  (should-not (string-match-p "done old" (buffer-string)))
                  (let ((moved (sync-spec--read done-file)))
                    (should (string-match-p "cancelled no done" moved))
                    (should (string-match-p "done old" moved))))
              (with-current-buffer buf (set-buffer-modified-p nil))
              (kill-buffer buf))))))))

;;; #17: :display-context 'parents

(ert-deftest sync-spec-display-context-parents ()
  "`:display-context parents' displays ancestor tasks and enclosing headings."
  (should (eq (altodo--get-display-context-option
               '(:title "P" :type search-simple :pattern "tag:leaf"
                        :display-context parents))
              'parents))
  (let ((text (concat "# Project\n"                ; 1: heading
                      "[ ] root task\n"            ; 2: grandparent
                      "    [ ] sibling\n"          ; 3: unrelated sibling
                      "    [ ] parent task\n"      ; 4: parent
                      "        [ ] leaf #leaf\n"   ; 5: matched
                      "            leaf detail\n"  ; 6: multiline comment
                      "[ ] other root\n")))        ; 7: unrelated root
    (altodo-test-with-buffer text
      ;; Default (auto): omits multiline comment line 6, includes heading + ancestors.
      (let ((lines (sort (altodo--compute-display-lines '(5) 'parents) #'<)))
        (should (equal lines '(1 2 4 5))))
      ;; Explicit show-multiline t: includes multiline comment line 6.
      (let ((lines-mlc (sort (altodo--compute-display-lines '(5) 'parents t) #'<)))
        (should (equal lines-mlc '(1 2 4 5 6)))))))

;;; #19: #done ISO 8601 +/-HH offset and fractional seconds

(ert-deftest sync-spec-done-tag-short-offset-and-fraction ()
  "`altodo--done-tag-time' accepts +/-HH offsets and arbitrary fractional seconds."
  (let ((old-tz (current-time-zone)))
    (unwind-protect
        (progn
          (set-time-zone-rule "Asia/Tokyo")
          ;; 2026-10-01T20:00:00+00 is 2026-10-02 05:00:00 JST.
          (let ((t-short (altodo--done-tag-time "2026-10-01T20:00:00+00"))
                (t-jst (altodo--done-tag-time "2026-10-02T05:00:00+09"))
                (t-frac (altodo--done-tag-time "2026-10-01T20:00:00.123456789Z")))
            (should t-short)
            (should t-jst)
            (should t-frac)
            (should (equal (format-time-string "%Y-%m-%d" t-short) "2026-10-02"))
            (should (equal (format-time-string "%Y-%m-%d" t-jst) "2026-10-02"))
            (should (equal (format-time-string "%Y-%m-%d" t-frac) "2026-10-02"))))
      (set-time-zone-rule (cadr old-tz)))))

(provide 'sync-common-spec-test)
;;; sync-common-spec-test.el ends here
