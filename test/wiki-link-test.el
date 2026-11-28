;;; wiki-link-test.el --- Tests for wiki-link resolution in altodo-mode  -*- lexical-binding: t; -*-

;;; Commentary:

;; Verify that markdown-mode wiki links (`[[...]]') inside `altodo-mode'
;; buffers open the exact written path without appending `.altodo', preserve
;; the auto-detected major mode of the target file, fontify missing links
;; accurately, and leave plain `markdown-mode' buffers unaffected.

;;; Code:

(add-to-list 'load-path
             (file-name-directory (or load-file-name buffer-file-name)))
(require 'altodo-test-helper)

(defun altodo-test--write-file (path content)
  "Create parent directories of PATH and write CONTENT into PATH."
  (make-directory (file-name-directory path) t)
  (with-temp-file path
    (insert content)))

(ert-deftest wiki-link-md-path-no-altodo-extension ()
  "Wiki link to a .md file opens the exact .md path without appending .altodo."
  (altodo-test-with-temp-dir dir
    (let* ((todo-file (expand-file-name "project.altodo" dir))
           (rel-target ".claude/memo/issue/T20261118-2_poc_plan/memo.md")
           (target-file (expand-file-name rel-target dir))
           (markdown-enable-wiki-links t)
           todo-buf opened-buf)
      (altodo-test--write-file target-file "# PoC Plan\n")
      (altodo-test--write-file todo-file
                               (format "[ ] Confirm [[%s]]\n" rel-target))
      (unwind-protect
          (progn
            (setq todo-buf (find-file-noselect todo-file))
            (with-current-buffer todo-buf
              (altodo-mode)
              (goto-char (point-min))
              (search-forward "memo.md")
              (should (markdown-wiki-link-p))
              (should (equal (markdown-convert-wiki-link-to-filename
                              (markdown-wiki-link-link))
                             rel-target))
              (markdown-follow-thing-at-point nil)
              (setq opened-buf (current-buffer))
              (should (equal (file-truename (buffer-file-name opened-buf))
                             (file-truename target-file)))
              (should (derived-mode-p 'markdown-mode))
              (should-not (derived-mode-p 'altodo-mode))
              (should (string-match-p "# PoC Plan" (buffer-string)))))
        (when (buffer-live-p opened-buf) (kill-buffer opened-buf))
        (when (buffer-live-p todo-buf) (kill-buffer todo-buf))))))

(ert-deftest wiki-link-extensionless-opens-verbatim-without-altodo ()
  "Extensionless wiki links never append .altodo in `altodo-mode'."
  (altodo-test-with-temp-dir dir
    (let* ((todo-file (expand-file-name "project.altodo" dir))
           (existing-file (expand-file-name "Makefile" dir))
           (missing-file (expand-file-name "other" dir))
           (markdown-enable-wiki-links t)
           todo-buf opened-existing opened-missing)
      (altodo-test--write-file existing-file "all:\n\t@true\n")
      (altodo-test--write-file todo-file
                               "[ ] Check [[Makefile]] and [[other]]\n")
      (unwind-protect
          (progn
            (setq todo-buf (find-file-noselect todo-file))
            (with-current-buffer todo-buf
              (altodo-mode)
              (should (equal (markdown-convert-wiki-link-to-filename "Makefile")
                             "Makefile"))
              (should (equal (markdown-convert-wiki-link-to-filename "other")
                             "other"))
              (goto-char (point-min))
              (search-forward "Makefile")
              (markdown-follow-wiki-link-at-point)
              (setq opened-existing (current-buffer))
              (should (equal (file-truename (buffer-file-name opened-existing))
                             (file-truename existing-file)))
              (should-not (derived-mode-p 'markdown-mode)))
            (with-current-buffer todo-buf
              (goto-char (point-min))
              (search-forward "other")
              (markdown-follow-wiki-link-at-point)
              (setq opened-missing (current-buffer))
              (should (equal (expand-file-name (buffer-file-name opened-missing))
                             (expand-file-name missing-file)))
              (should-not (derived-mode-p 'markdown-mode))))
        (when (buffer-live-p opened-missing) (kill-buffer opened-missing))
        (when (buffer-live-p opened-existing) (kill-buffer opened-existing))
        (when (buffer-live-p todo-buf) (kill-buffer todo-buf))))))

(ert-deftest wiki-link-non-markdown-preserves-major-mode ()
  "Opening non-Markdown files via wiki links preserves their major mode."
  (altodo-test-with-temp-dir dir
    (let* ((todo-file (expand-file-name "project.altodo" dir))
           (txt-file (expand-file-name "notes.txt" dir))
           (el-file (expand-file-name "helper.el" dir))
           (altodo-file (expand-file-name "other.altodo" dir))
           (auto-mode-alist (cons '("\\.altodo\\'" . altodo-mode) auto-mode-alist))
           (markdown-enable-wiki-links t)
           todo-buf opened-txt opened-el opened-altodo)
      (altodo-test--write-file txt-file "plain text\n")
      (altodo-test--write-file el-file "(message \"hi\")\n")
      (altodo-test--write-file altodo-file "[ ] other task\n")
      (altodo-test--write-file todo-file
                               "[ ] [[notes.txt]] [[helper.el]] [[other.altodo]]\n")
      (unwind-protect
          (progn
            (setq todo-buf (find-file-noselect todo-file))
            (with-current-buffer todo-buf
              (altodo-mode)
              (markdown-follow-wiki-link "notes.txt")
              (setq opened-txt (current-buffer))
              (should (equal (file-truename (buffer-file-name opened-txt))
                             (file-truename txt-file)))
              (should (derived-mode-p 'text-mode))
              (should-not (derived-mode-p 'markdown-mode)))
            (with-current-buffer todo-buf
              (markdown-follow-wiki-link "helper.el")
              (setq opened-el (current-buffer))
              (should (equal (file-truename (buffer-file-name opened-el))
                             (file-truename el-file)))
              (should (derived-mode-p 'emacs-lisp-mode)))
            (with-current-buffer todo-buf
              (markdown-follow-wiki-link "other.altodo")
              (setq opened-altodo (current-buffer))
              (should (equal (file-truename (buffer-file-name opened-altodo))
                             (file-truename altodo-file)))
              (should (derived-mode-p 'altodo-mode))))
        (when (buffer-live-p opened-altodo) (kill-buffer opened-altodo))
        (when (buffer-live-p opened-el) (kill-buffer opened-el))
        (when (buffer-live-p opened-txt) (kill-buffer opened-txt))
        (when (buffer-live-p todo-buf) (kill-buffer todo-buf))))))

(ert-deftest wiki-link-alias-spaces-and-multiline-comment ()
  "Aliased links, paths with spaces, and links in comments resolve verbatim."
  (altodo-test-with-temp-dir dir
    (let* ((todo-file (expand-file-name "project.altodo" dir))
           (space-rel "my notes/plan.md")
           (space-file (expand-file-name space-rel dir))
           (markdown-enable-wiki-links t)
           todo-buf)
      (altodo-test--write-file space-file "# Plan\n")
      (altodo-test--write-file
       todo-file
       (concat "[ ] Task\n"
               "    [[Plan Alias|my notes/plan.md]]\n"
               "/// [[my notes/plan.md|Plan Alias]]\n"))
      (unwind-protect
          (progn
            (setq todo-buf (find-file-noselect todo-file))
            (with-current-buffer todo-buf
              (altodo-mode)
              (let ((markdown-wiki-link-alias-first t))
                (goto-char (point-min))
                (search-forward "Plan Alias")
                (should (markdown-wiki-link-p))
                (should (equal (markdown-convert-wiki-link-to-filename
                                (markdown-wiki-link-link))
                               space-rel)))
              (let ((markdown-wiki-link-alias-first nil))
                (goto-char (point-min))
                (search-forward "/// [[my")
                (should (markdown-wiki-link-p))
                (should (equal (markdown-convert-wiki-link-to-filename
                                (markdown-wiki-link-link))
                               space-rel)))))
        (when (buffer-live-p todo-buf) (kill-buffer todo-buf))))))

(ert-deftest wiki-link-fontify-missing-recognizes-existing-md ()
  "With `markdown-wiki-link-fontify-missing', existing .md gets link face."
  (altodo-test-with-temp-dir dir
    (let* ((todo-file (expand-file-name "project.altodo" dir))
           (rel-target ".claude/memo/memo.md")
           (target-file (expand-file-name rel-target dir))
           (markdown-enable-wiki-links t)
           (markdown-wiki-link-fontify-missing t)
           todo-buf)
      (altodo-test--write-file target-file "# Memo\n")
      (altodo-test--write-file
       todo-file
       (format "[ ] [[%s]] and [[missing.md]]\n" rel-target))
      (unwind-protect
          (progn
            (setq todo-buf (find-file-noselect todo-file))
            (with-current-buffer todo-buf
              (altodo-mode)
              (goto-char (point-min))
              (search-forward "memo.md")
              (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                          'markdown-link-face))
              (search-forward "missing.md")
              (should (eq (get-text-property (match-beginning 0) 'font-lock-face)
                          'markdown-missing-link-face))))
        (when (buffer-live-p todo-buf) (kill-buffer todo-buf))))))

(ert-deftest wiki-link-preserves-match-data ()
  "Converting a wiki link does not overwrite the caller's match data."
  (altodo-test-with-buffer "[ ] test\n"
    (should (string-match "foo\\(bar\\)" "foobar"))
    (should (equal (markdown-convert-wiki-link-to-filename "dir/memo.md")
                   "dir/memo.md"))
    (should (equal (match-string 1 "foobar") "bar"))))

(ert-deftest wiki-link-search-types-helper ()
  "Search-type helper merges legacy flags without duplicates."
  (let ((markdown-wiki-link-search-type nil)
        (markdown-wiki-link-search-subdirectories nil)
        (markdown-wiki-link-search-parent-directories nil))
    (should (null (altodo--wiki-link-search-types))))
  (let ((markdown-wiki-link-search-type nil)
        (markdown-wiki-link-search-subdirectories t)
        (markdown-wiki-link-search-parent-directories nil))
    (should (equal (altodo--wiki-link-search-types) '(sub-directories))))
  (let ((markdown-wiki-link-search-type nil)
        (markdown-wiki-link-search-subdirectories nil)
        (markdown-wiki-link-search-parent-directories t))
    (should (equal (altodo--wiki-link-search-types) '(parent-directories))))
  (let ((markdown-wiki-link-search-type '(sub-directories parent-directories))
        (markdown-wiki-link-search-subdirectories t)
        (markdown-wiki-link-search-parent-directories t))
    (should (equal (altodo--wiki-link-search-types)
                   '(sub-directories parent-directories)))))

(ert-deftest wiki-link-resolve-path-search-types ()
  "Path resolver handles sub-directories, parent-directories, project, and edges."
  (altodo-test-with-temp-dir root
    (let* ((sub-dir (expand-file-name "work/sub/" root))
           (nested-target (expand-file-name "work/sub/deep/memo.md" root))
           (dot-decoy (expand-file-name "work/sub/deep/memoXmd" root))
           (parent-target (expand-file-name "shared/doc.md" root))
           (proj-target (expand-file-name "docs/spec.md" root)))
      (make-directory sub-dir t)
      (altodo-test--write-file nested-target "# Nested\n")
      (altodo-test--write-file dot-decoy "# Decoy\n")
      (altodo-test--write-file parent-target "# Parent\n")
      (altodo-test--write-file proj-target "# Project\n")
      ;; Nil directory, empty name, and absolute path return verbatim.
      (should (equal (altodo--resolve-wiki-link-path "a.md" nil '(sub-directories))
                     "a.md"))
      (should (equal (altodo--resolve-wiki-link-path "" sub-dir '(sub-directories))
                     ""))
      (should (equal (altodo--resolve-wiki-link-path nested-target sub-dir nil)
                     nested-target))
      ;; Sub-directory search finds literal filename (not regex wildcard decoy).
      (should (equal (file-truename
                      (altodo--resolve-wiki-link-path
                       "memo.md" sub-dir '(sub-directories)))
                     (file-truename nested-target)))
      (should (equal (altodo--resolve-wiki-link-path
                      "memo.md" sub-dir nil)
                     "memo.md"))
      ;; Non-existent directory does not signal an error during recursive search.
      (let ((missing-dir (expand-file-name "no-such-dir/" root)))
        (should (equal (altodo--resolve-wiki-link-path
                        "memo.md" missing-dir '(sub-directories))
                       "memo.md"))
        (cl-letf (((symbol-function 'markdown--project-root) (lambda () missing-dir)))
          (should (equal (altodo--resolve-wiki-link-path
                          "spec.md" sub-dir '(project))
                         "spec.md"))))
      ;; Relative path with slash is not passed to recursive basename search.
      (should (equal (altodo--resolve-wiki-link-path
                      "deep/missing.md" sub-dir '(sub-directories))
                     "deep/missing.md"))
      ;; Parent-directory search finds relative path in ancestor, nil when missing.
      (should (equal (file-truename
                      (altodo--resolve-wiki-link-path
                       "shared/doc.md" sub-dir '(parent-directories)))
                     (file-truename parent-target)))
      (should (equal (altodo--resolve-wiki-link-path
                      "shared/missing.md" sub-dir '(parent-directories))
                     "shared/missing.md"))
      ;; Project search uses `markdown--project-root' and tolerates nil root.
      (cl-letf (((symbol-function 'markdown--project-root) (lambda () root)))
        (should (equal (file-truename
                        (altodo--resolve-wiki-link-path
                         "spec.md" sub-dir '(project)))
                       (file-truename proj-target))))
      (cl-letf (((symbol-function 'markdown--project-root) (lambda () nil)))
        (should (equal (altodo--resolve-wiki-link-path
                        "spec.md" sub-dir '(project))
                       "spec.md"))))))

(ert-deftest wiki-link-other-window-and-unsaved-buffer ()
  "Following a wiki link honors OTHER and signals an error without a file."
  (altodo-test-with-buffer "[ ] [[memo.md]]\n"
    (should-error (markdown-follow-wiki-link "memo.md") :type 'user-error))
  (altodo-test-with-temp-dir dir
    (let* ((todo-file (expand-file-name "project.altodo" dir))
           (captured nil))
      (altodo-test--write-file todo-file "[ ] [[memo.md]]\n")
      (let ((todo-buf (find-file-noselect todo-file)))
        (unwind-protect
            (with-current-buffer todo-buf
              (altodo-mode)
              (cl-letf (((symbol-function 'find-file-other-window)
                         (lambda (f &rest _)
                           (setq captured (list 'other f default-directory)))))
                (markdown-follow-wiki-link "memo.md" t)
                (should (equal (car captured) 'other))
                (should (equal (cadr captured) "memo.md"))
                (should (equal (file-truename (nth 2 captured))
                               (file-truename (file-name-directory todo-file))))))
          (when (buffer-live-p todo-buf) (kill-buffer todo-buf)))))))

(ert-deftest wiki-link-plain-markdown-mode-unaffected ()
  "Plain `markdown-mode' buffers keep standard wiki-link conversion."
  (altodo-test-with-temp-dir dir
    (let* ((md-file (expand-file-name "index.md" dir))
           (other-md (expand-file-name "other.md" dir))
           (markdown-enable-wiki-links t)
           md-buf opened-buf)
      ;; Ensure altodo-mode advice is active before testing markdown-mode.
      (altodo-test-with-buffer "[ ] init\n"
        (should (derived-mode-p 'altodo-mode)))
      (altodo-test--write-file md-file "See [[other]]\n")
      (altodo-test--write-file other-md "# Other\n")
      (unwind-protect
          (progn
            (setq md-buf (find-file-noselect md-file))
            (with-current-buffer md-buf
              (markdown-mode)
              (should (equal (markdown-convert-wiki-link-to-filename "other")
                             "other.md"))
              (markdown-follow-wiki-link "other")
              (setq opened-buf (current-buffer))
              (should (equal (file-truename (buffer-file-name opened-buf))
                             (file-truename other-md)))
              (should (derived-mode-p 'markdown-mode))))
        (when (buffer-live-p opened-buf) (kill-buffer opened-buf))
        (when (buffer-live-p md-buf) (kill-buffer md-buf))))))

(provide 'wiki-link-test)
;;; wiki-link-test.el ends here
