;;; test.el --- unit tests for bazel.el  -*- lexical-binding: t; -*-

;; Copyright 2020-2024, 2026 Google LLC
;;
;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at
;;
;;     https://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.

;;; Commentary:

;; Unit tests for bazel.el.

;;; Code:

(require 'bazel)

(require 'add-log)
(require 'browse-url)
(require 'cl-lib)
(require 'compile)
(require 'eieio)
(require 'eldoc)
(require 'ert)
(require 'ert-x)
(require 'faces)
(require 'ffap)
(require 'flymake)
(require 'font-lock)
(require 'htmlfontify)
(require 'imenu)
(require 'org)
(require 'ob-shell)
(require 'project)
(require 'rx)
(require 'seq)
(require 'speedbar)
(require 'subr-x)
(require 'syntax)
(require 'tramp)
(require 'url)
(require 'vc-git)
(require 'warnings)
(require 'which-func)
(require 'xref)

(require 'elisp/runfiles/runfiles)
(require 'go-mode)
(require 'refactor)

(defconst bazel-test--directory
  ;; https://bazel.build/reference/test-encyclopedia#initial-conditions
  (substitute-in-file-name "$TEST_SRCDIR/$TEST_WORKSPACE/")
  "Directory with data dependencies for this package.")

(defvar bazel-test--log nil
  "File name of the //dev:log program.")

(defvar bazel-test--buildifier nil
  "File name of the Buildifier program.")

(cl-destructuring-bind (log buildifier) command-line-args-left
  (setq command-line-args-left nil
        bazel-test--log (elisp/runfiles/rlocation log)
        bazel-test--buildifier (elisp/runfiles/rlocation buildifier)))

;;;; Helper macros

(eval-when-compile
  (defmacro bazel-test--with-workspace (name org-file &rest body)
    "Create a new temporary Bazel workspace directory.
Bind the name of the workspace directory to NAME and execute BODY while
the directory exists.  Remove the directory and all its contents once
BODY finishes successfully.  NAME will be a directory name, not a
directory file name; see Info node ‘(elisp) Directory Names’.
Initially, the directory will contain an empty MODULE.bazel file as
boundary sentinel, a subdirectory ‘bazel-output-base’ to serve as output
base tree, and a symbolic link ‘bazel-out’ to an empty output directory;
see URL ‘https://bazel.build/remote/output-directories’.  If ORG-FILE is
non-nil, tangle code blocks in ORG-FILE into the workspace directory
first using ‘bazel-test--tangle’."
    (declare (ftype (function (symbol t &rest t) t))
             (debug (symbolp form body))
             (indent 2))
    (cl-check-type name symbol)
    (cl-with-gensyms (dir workspace output-base file)
      `(let* ((,dir (make-temp-file "bazel-mode-test-" :dir-flag))
              (,workspace (file-name-concat ,dir "workspace"))
              (,output-base (file-name-concat ,workspace "bazel-output-base"))
              ;; Prevent accidentally running Bazel or Buildifier.
              (bazel-command '("/invalid/bazel"))
              (bazel-buildifier-command "/invalid/buildifier"))
         (ert-info (,workspace :prefix "Workspace: ")
           (bazel-test--set-up-workspace ,workspace ,output-base)
           (prog2 (when-let* ((,file ,org-file))
                    (bazel-test--tangle ,workspace ,file))
               (let ((process-environment
                      (append (elisp/runfiles/env-vars) process-environment))
                     (,name (file-name-as-directory ,workspace)))
                 ,@body)
             (delete-directory ,dir :recursive))))))

  (defmacro bazel-test--with-buffers (&rest body)
    "Evaluate BODY and kill all buffers that it created."
    (declare (ftype (function (&rest t) t)) (debug t) (indent 0))
    (cl-with-gensyms (buffers)
      `(let ((,buffers (buffer-list)))
         (unwind-protect
             ,(macroexp-progn body)
           (dolist (buffer (buffer-list))
             (unless (memq buffer ,buffers) (kill-buffer buffer)))))))

  (defmacro bazel-test--wait-for (message condition)
    "Busy wait for CONDITION to become non-nil.
MESSAGE is a message for ‘ert-info’."
    (declare (ftype (function (t t) t)) (debug t) (indent 1))
    `(ert-info (,message)
       (ert-info (,(prin1-to-string condition) :prefix "Condition: ")
         (with-timeout (10 (ert-fail "Timed out waiting for condition"))
           (while (not ,condition)
             (sleep-for 0.1))))
       nil)))

;;;; ERTS tests

(ert-deftest bazel/erts ()
  "Run ERTS tests.
See Info node ‘(ert) erts files’."
  (let ((hfy-optimizations '(merge-adjacent-tags body-text-only)))
    (ert-test-erts-file (expand-file-name "test.erts" bazel-test--directory))))

;;;; Unit tests

(ert-deftest bazel-mode-flymake ()
  "Unit test for the ‘bazel-mode-flymake’ Flymake backend."
  (bazel-test--with-workspace dir "flymake.org"
    (ert-with-test-buffer (:name "buildifier.bzl")
      (bazel-test--visit dir "buildifier.bzl")
      (let ((bazel-buildifier-command bazel-test--buildifier)
            (flymake-diagnostic-functions '(bazel-mode-flymake))
            (warning-minimum-log-level :debug)
            (diagnostics ()))
        (flymake-mode)
        (flymake-start)
        (should (flymake-is-running))
        (should (equal (flymake-running-backends) '(bazel-mode-flymake)))
        ;; Wait for the backend to start reporting.
        (bazel-test--wait-for "Waiting for backend to start reporting"
          (memq #'bazel-mode-flymake (flymake-reporting-backends)))
        ;; Give the backend some time to report.
        (bazel-test--wait-for "Waiting for diagnostics to arrive"
          (flymake-diagnostics))
        (dolist (diag (flymake-diagnostics))
          (ert-info ((prin1-to-string diag))
            (should (eq (flymake-diagnostic-buffer diag) (current-buffer)))
            (should (eq (flymake-diagnostic-type diag) :warning))
            (let ((begin (flymake-diagnostic-beg diag))
                  (end (flymake-diagnostic-end diag)))
              (push (list begin
                          (buffer-substring-no-properties begin end)
                          (flymake-diagnostic-text diag))
                    diagnostics))))
        (should (equal
                 (sort diagnostics #'car-less-than-car)
                 `((1
                    "def foo(bar):"
                    ,(concat "The file has no module docstring. "
                             "[module-docstring] "
                             "(https://github.com/bazel-contrib/buildtools/blob/main/WARNINGS.md#module-docstring)"))
                   (9
                    "bar"
                    ,(concat "Variable \"bar\" is unused. Please remove it. "
                             "[unused-variable] "
                             "(https://github.com/bazel-contrib/buildtools/blob/main/WARNINGS.md#unused-variable)"))
                   (19
                    "\"\"\" \"\"\""
                    ,(concat "The docstring for the function \"foo\" "
                             "should start with a one-line summary. "
                             "[function-docstring-header] "
                             "(https://github.com/bazel-contrib/buildtools/blob/main/WARNINGS.md#function-docstring-header)"))
                   (31
                    "a"
                    ,(concat "Variable \"a\" is unused. Please remove it. "
                             "[unused-variable] "
                             "(https://github.com/bazel-contrib/buildtools/blob/main/WARNINGS.md#unused-variable)"))
                   (35
                    "1 / 2"
                    ,(concat "The \"/\" operator for integer division "
                             "is deprecated in favor of \"//\". "
                             "[integer-division] "
                             "(https://github.com/bazel-contrib/buildtools/blob/main/WARNINGS.md#integer-division)")))))))))

(ert-deftest bazel-mode-flymake/source-buffer-killed ()
  "Unit test for the ‘bazel-mode-flymake’ Flymake backend.
Check that the Flymake backend behaves well if the source buffer
gets killed early."
  (ert-with-message-capture messages
    (bazel-test--with-workspace dir "flymake.org"
      (let ((bazel-buildifier-command (expand-file-name "buildifier" dir))
            (warning-minimum-log-level :debug)
            (signal-file (expand-file-name "signal" dir)))
        (with-environment-variables
            (("BUILDIFIER_PROGRAM" (file-name-unquote bazel-test--buildifier))
             ("BUILDIFIER_SIGNAL_FILE" (file-name-unquote signal-file)))
          (ert-with-test-buffer (:name "buildifier.bzl")
            (bazel-test--visit dir "buildifier.bzl")
            (let ((flymake-diagnostic-functions '(bazel-mode-flymake)))
              (flymake-mode)
              (flymake-start)
              (should (flymake-is-running))
              (should (equal (flymake-running-backends) '(bazel-mode-flymake))))
            ;; Wait for a Buildifier process to start before killing the buffer.
            (bazel-test--wait-for "Waiting for Buildifier process to start"
              (bazel-test--buildifier-running-p)))
          ;; Now allow the fake Buildifier to proceed.
          (write-region "" nil signal-file nil nil nil 'excl)
          ;; Wait for fake Buildifier to finish.
          (bazel-test--wait-for "Waiting for Buildifier process to finish"
            (not (bazel-test--buildifier-running-p))))))
    ;; This shouldn’t have caused any warnings or errors.
    (should-not (string-match-p (rx bol (or "Emergency" "Error" "Warning"))
                                messages))))

(ert-deftest bazel-mode/xref ()
  "Unit test for XRef support."
  (let ((definitions ()))
    (bazel-test--with-workspace dir "xref.org"
      (ert-with-test-buffer (:name "BUILD")
        (bazel-test--visit dir "BUILD")
        (bazel-build-mode)
        (let ((case-fold-search nil)
              (search-spaces-regexp nil)
              (exec-path (list dir))
              (bazel-command '("bazel.mock")))
          (forward-comment (point-max))
          ;; Search for all sources and dependencies.  These are strings that
          ;; stand on their own in a line.
          (while (re-search-forward (rx bol (* blank) ?\") nil t)
            (let ((backend (xref-find-backend)))
              (should (eq backend 'bazel-mode))
              (ert-info ((format "line %d, %s" (line-number-at-pos)
                                 (buffer-substring-no-properties
                                  (1- (point)) (line-end-position))))
                (let ((identifier (xref-backend-identifier-at-point backend)))
                  (should (stringp identifier))
                  (should (equal (expand-file-name
                                  (get-text-property 0 'bazel-mode-workspace
                                                     identifier))
                                 (file-name-as-directory dir)))
                  (let* ((defs (xref-backend-definitions backend identifier))
                         (def (car-safe defs)))
                    (should (consp defs))
                    ;; Check that ‘xref-backend-definitions’ still works if the
                    ;; magic text properties aren’t present.  This allows users
                    ;; to invoke ‘xref-find-definitions’ and enter a target
                    ;; manually.
                    (should
                     (equal defs
                            (xref-backend-definitions
                             backend (substring-no-properties identifier))))
                    ;; We only expect one definition for now.
                    (should-not (cdr defs))
                    (should (xref-item-p def))
                    (should (equal (xref-item-summary def) identifier))
                    (let ((ref-file (buffer-file-name
                                     (marker-buffer
                                      (xref-location-marker
                                       (xref-item-location def))))))
                      (push (list (substring-no-properties identifier)
                                  (file-relative-name
                                   ;; Work around https://bugs.gnu.org/46219.
                                   (file-name-unquote ref-file)
                                   (file-name-unquote dir)))
                            definitions))))))))
        ;; Test completions.
        (let ((table (xref-backend-identifier-completion-table 'bazel-mode)))
          (should (equal (try-completion ":" table) ":"))
          (should (equal (all-completions ":" table)
                         '("lib" "bin" "aaa.cc" "bazel.mock")))
          (should (equal (completion-boundaries ":" table nil "") '(1 . 0))))
        ;; Test ‘bazel-show-consuming-target’.
        (let* ((build-buffer (current-buffer))
               (jumps 0)
               (xref-after-jump-hook (list (lambda () (cl-incf jumps)))))
          (ert-with-test-buffer (:name "aaa.cc")
            (bazel-test--visit dir "aaa.cc")
            (ert-simulate-command '(bazel-show-consuming-target)))
          (should (eql jumps 1))
          (should (eq (current-buffer) build-buffer))
          (should (looking-at-p (rx "lib"))))))
    (should (equal (nreverse definitions)
                   '(("//:aaa.cc" "aaa.cc")
                     ("//:dir/bbb.cc" "dir/bbb.cc")
                     ("//:aaa.cc" "aaa.cc")
                     ("//:aaa.cc" "aaa.cc")
                     ("//pkg:ccc.cc" "pkg/ccc.cc")
                     ("@ws//pkg:ddd.cc"
                      "bazel-output-base/external/ws+/pkg/ddd.cc")
                     ("//:lib" "BUILD")
                     ("//:lib" "BUILD")
                     ("//pkg:pkg" "pkg/BUILD")
                     ("//pkg:lib" "pkg/BUILD"))))))

(ert-deftest bazel-mode/ffap ()
  "Unit test for ‘find-file-at-point’ support."
  (bazel-test--with-workspace dir "find-file-at-point.org"
    (ert-with-test-buffer (:name "aaa.c")
      (bazel-test--visit dir "pkg/aaa.c")
      (let ((case-fold-search nil)
            (search-spaces-regexp nil))
        (search-forward "\"" (line-end-position))
        (should (equal (ffap-file-at-point)
                       (expand-file-name "aaa.h" dir)))
        (forward-line)
        (search-forward "\"" (line-end-position))
        (forward-comment (point-max))
        (should (equal
                 (ffap-file-at-point)
                 (expand-file-name "bazel-output-base/external/repo+/bbb.h"
                                   dir)))))))

(ert-deftest bazel-build-mode/fill ()
  "Check that magic comments are left alone."
  (ert-with-test-buffer (:name "BUILD")
    (bazel-test--visit bazel-test--directory "testdata/fill.BUILD")
    (bazel-build-mode)
    (let ((before (buffer-string)))
      (while (search-forward "# Test paragraph" nil t)
        (ert-info ((format "fill-paragraph on line %d" (line-number-at-pos)))
          (fill-paragraph)
          (should (equal (buffer-string) before)))))))

(ert-deftest bazel-mode/compile ()
  "Check that \\[next-error] jumps to the correct places."
  (bazel-test--with-workspace dir "compile.org"
    (ert-with-test-buffer (:name "Bazel output")
      (let* ((file nil) (line nil)
             (next-error-move-function
              (lambda (_from to)
                (goto-char to)
                (setq file buffer-file-name
                      line (buffer-substring-no-properties
                            (line-beginning-position) (line-end-position)))))
             (case-fold-search nil)
             (search-spaces-regexp nil)
             (compilation-skip-to-next-location nil)
             ;; We set the compilation directory to a subdirectory.  Bazel still
             ;; prints filenames relative to the workspace root.
             (compilation-directory (expand-file-name "package/" dir)))
        (bazel-test--visit dir "bazel.out")
        (compilation-minor-mode)
        (ert-info ("Deprecation warning")
          (compilation-next-error 1)
          (should (looking-at-p
                   (rx bol "WARNING: package/BUILD:3:11: target "
                       "'//package:test' is deprecated: Deprecated!" eol)))
          (save-current-buffer (compile-goto-error))
          (should (equal file (expand-file-name "package/BUILD" dir)))
          (should (equal line "cc_library(")))
        (ert-info ("Target failure")
          (compilation-next-error 1)
          (should (looking-at-p
                   (rx bol "ERROR: package/BUILD:3:11: "
                       "Compiling package/test.cc failed: ")))
          (save-current-buffer (compile-goto-error))
          (should (equal file (expand-file-name "package/BUILD" dir)))
          (should (equal line "cc_library(")))
        (ert-info ("Compiler error")
          (compilation-next-error 1)
          (save-current-buffer (compile-goto-error))
          (should (equal file (expand-file-name "package/test.cc" dir)))
          (should (equal line "UnknownType foo;")))
        (ert-info ("No more errors")
          (should-error (compilation-next-error 1)))))))

(ert-deftest bazel-build-mode/imenu ()
  "Check that ‘imenu’ finds BUILD rule targets."
  (bazel-test--with-workspace dir "xref.org"
    (ert-with-test-buffer (:name "BUILD")
      (bazel-test--visit dir "BUILD")
      (bazel-build-mode)
      (let ((imenu-use-markers nil))
        (should (equal (funcall imenu-create-index-function)
                       '(("lib" . 102) ("bin" . 286)))))
      (let ((imenu-use-markers t))
        (should (equal (funcall imenu-create-index-function)
                       `(("lib" . ,(copy-marker 102))
                         ("bin" . ,(copy-marker 286)))))))))

(ert-deftest bazel-mode/speedbar ()
  "Check that \\[speedbar] detects BUILD files."
  (bazel-test--with-workspace dir "speedbar.org"
    (ert-with-test-buffer (:name "Speedbar listing")
      (speedbar-default-directory-list dir 0)
      (goto-char (point-min))
      (let ((case-fold-search nil)
            (search-spaces-regexp nil))
        (search-forward "BUILD")))))

(ert-deftest bazel-mode/triple-quoted-strings ()
  "Check that triple-quoted strings work as expected."
  ;; See https://bazel.build/rules/lib/string.
  (ert-with-test-buffer (:name "BUILD")
    (bazel-build-mode)
    (insert "\"\"\"\n\"foo\"\n\"\"\"\n")
    (font-lock-flush)
    (font-lock-ensure)
    (goto-char (point-min))
    (while (not (eobp))
      (ert-info ((format "at position %d; rest of buffer is %S"
                         (point)
                         (buffer-substring-no-properties (point) (point-max))))
        (let* ((state (syntax-ppss))
               (context (syntax-ppss-context state)))
          (should (eq (ppss-depth state) 0))
          (should-not (eq context 'comment))
          (when (< 4 (point) (- (point-max) 5))
            (should (eq context 'string))
            (should (eql (ppss-comment-or-string-start state) 3))))
        (should (eq (face-at-point)
                    (and (< (point) (1- (point-max))) 'font-lock-string-face)))
        (forward-char)))))

(ert-deftest bazel/project ()
  "Test project support for Bazel workspaces."
  (bazel-test--with-workspace dir "project.org"
    (let ((project (project-current nil dir)))
      (should project)
      (should (bazel-workspace-p project))
      (should (bazel-workspace-root project))
      (should (directory-name-p (bazel-workspace-root project)))
      (should (file-directory-p (bazel-workspace-root project)))
      (should (file-equal-p (bazel-workspace-root project) dir))
      (should (file-equal-p (project-root project) dir))
      (should-not (project-external-roots project)))))

(ert-deftest bazel/project/sentinels ()
  "Test that we find all known workspace sentinels."
  (bazel-test--with-workspace dir nil
    ;; Delete existing sentinel so we can test for the others.
    (delete-file (file-name-concat dir "MODULE.bazel"))
    (let ((subdir (expand-file-name "subdir" dir))
          (coding-system-for-write 'us-ascii-unix)
          (write-region-annotate-functions nil)
          (write-region-post-annotation-function nil))
      (make-directory subdir)
      (dolist (sentinel '("WORKSPACE" "WORKSPACE.bazel"
                          "MODULE.bazel" "REPO.bazel"))
        (ert-info (sentinel :prefix "Sentinel file: ")
          (let ((file (expand-file-name sentinel dir)))
            (write-region "" nil file nil nil nil 'excl)
            (let ((project (project-current nil subdir)))
              (should project)
              (should (bazel-workspace-p project))
              (should (bazel-workspace-root project))
              (should (directory-name-p (bazel-workspace-root project)))
              (should (file-directory-p (bazel-workspace-root project)))
              (should (file-equal-p (bazel-workspace-root project) dir))
              (should (file-equal-p (project-root project) dir)))
            (delete-file file)))))))

(ert-deftest bazel/project-files ()
  "Test ‘project-files’ support for Bazel workspaces."
  (skip-unless (executable-find find-program))
  (bazel-test--with-workspace dir "project.org"
    ;; Unquote to work around https://bugs.gnu.org/47799.
    (let* ((dir (file-name-unquote dir))
           (project (project-current nil dir))
           (files (project-files project)))
      (should project)
      (should (bazel-workspace-p project))
      (should files)
      (should (seq-set-equal-p
               (cl-loop for file in files collect (file-relative-name file dir))
               '(".bazelignore" "MODULE.bazel" "package/BUILD"))))))

(ert-deftest bazel-test/coverage ()
  "Test coverage parsing and display."
  ;; Set up a fake repository and execution root.  We use DIR for both.
  (bazel-test--with-workspace dir "coverage.org"
    (let ((package-dir (expand-file-name "src/main/java/example" dir)))
      (ert-with-test-buffer (:name "Example.java")
        (bazel-test--visit package-dir "Example.java")
        (java-mode)
        (let ((case-fold-search nil)
              (search-spaces-regexp nil))
          ;; The coverage overlays don’t logically change the buffer contents.
          ;; Ensure that the code works even if the buffer is read-only.
          (setq buffer-read-only t)
          (ert-with-test-buffer (:name "Bazel output")
            (let ((default-directory dir)
                  (bazel-display-coverage 'local))
              (insert-file-contents (expand-file-name "bazel.out" dir))
              ;; Simulate successful exit of the Bazel process.
              (run-hook-with-args 'compilation-finish-functions
                                  (current-buffer) "finished\n")))
          (ert-info ("Comment line")
            ;; Package declaration isn’t covered at all.
            (should (looking-at-p (rx bol "package ")))
            (should-not (face-at-point)))
          (ert-info ("Line with branching statement")
            (search-forward "if (arg)")
            (should (eq (face-at-point) 'bazel-covered-line))
            (should (> left-margin-width 0))
            (let ((before-string (get-char-property (point) 'before-string)))
              (should (stringp before-string))
              (pcase (get-text-property 0 'display before-string)
                (`((margin left-margin) ,(and (pred stringp) margin-string))
                 (should (equal-including-properties
                          margin-string
                          (ert-propertized-string
                           '(face bazel-covered-line) "+"
                           '(face bazel-uncovered-line) "−"))))
                (otherwise
                 (ert-fail (list "Unexpected ‘display’ property" otherwise))))))
          (ert-info ("Covered line")
            (search-forward "return 137;")
            (backward-char)  ; overlay doesn’t extend beyond the end of the line
            (should (eq (face-at-point) 'bazel-covered-line)))
          (ert-info ("Uncovered line")
            (search-forward "return 42;")
            (backward-char)  ; overlay doesn’t extend beyond the end of the line
            (should (eq (face-at-point) 'bazel-uncovered-line)))
          (ert-info ("Removing coverage")
            (bazel-remove-coverage-display)
            ;; Now there shouldn’t be any faces or margins left in the buffer.
            (should (eql (next-single-char-property-change (point-min) 'face)
                         (point-max)))
            (should (eq left-margin-width 0))))))))

(ert-deftest bazel--target-completion-table/root-package ()
  "Test target completion in the root package."
  (bazel-test--with-workspace dir "target-completion-root.org"
    ;; The test cases are of the form (STRING PATTERN TRY ALL TEST BOUND).
    ;; STRING is the input string.  PATTERN specifies whether to complete target
    ;; patterns; if PATTERNS is ‘*’, try both with and without pattern
    ;; completion.  TRY, ALL, and TEST are the expected results of
    ;; ‘try-completion’, ‘all-completions’, and ‘test-completion’, respectively.
    ;; BOUND is the expected prefix completion bound returned by
    ;; ‘completion-bounds’.
    (pcase-dolist
        (`(,string ,pattern ,try ,all ,test ,bound)
         '(("" nil ""
            ("test" "foo_test" "foo_test.py" "test.cc" "//" "@") nil 0)
           ("" t ""
            ("test" "foo_test" ":all" ":all-targets" ":*" "..." "//" "@") nil 0)
           ("te" nil "test" ("test" "test.cc") nil 0)
           ("te" t "test" ("test") nil 0)
           ("test" nil "test" ("test" "test.cc") t 0)
           ("test" t t ("test") t 0)
           ("test.c" nil "test.cc" ("test.cc") nil 0)
           ("test.c" t nil () nil 0)
           ("a" * nil () nil 0)
           (":" t ":" ("test" "foo_test" "all" "all-targets" "*") nil 1)
           (":" nil ":" ("test" "foo_test" "foo_test.py" "test.cc") nil 1)
           (":te" nil ":test" ("test" "test.cc") nil 1)
           (":te" t ":test" ("test") nil 1)
           (":test" nil ":test" ("test" "test.cc") t 1)
           (":test" t t ("test") t 1)
           (":a" nil nil () nil 1)
           (":a" t ":all" ("all" "all-targets") nil 1)
           (":all" nil nil () nil 1)
           (":all" t ":all" ("all" "all-targets") t 1)
           (":all-targets" nil nil () nil 1)
           (":all-targets" t t ("all-targets") t 1)
           (":foo/bar" * nil () nil 1)
           ("package/" * nil () nil 0)
           ("package:" nil nil () nil 0)
           ("package:" t nil () nil 8)
           ("@" * nil () nil 1)
           ("@w" * nil () nil 1)
           ("/" * "//" ("//") nil 0)
           ("//" nil "//:" (":") nil 2)
           ("//" t "//" (":" "...") nil 2)
           ("//:" nil "//:" ("test" "foo_test" "foo_test.py" "test.cc") nil 3)
           ("//:" t "//:" ("test" "foo_test" "all" "all-targets" "*") nil 3)
           ("//:te" nil "//:test" ("test" "test.cc") nil 3)
           ("//:te" t "//:test" ("test") nil 3)
           ("//:test" nil "//:test" ("test" "test.cc") t 3)
           ("//:test" t t ("test") t 3)
           ("//:a" nil nil () nil 3)
           ("//:a" t "//:all" ("all" "all-targets") nil 3)
           ("//:all" nil nil () nil 3)
           ("//:all" t "//:all" ("all" "all-targets") t 3)
           ("//:all-targets" nil nil () nil 3)
           ("//:all-targets" t t ("all-targets") t 3)
           ("//:*" nil nil () nil 3)
           ("//:*" t t ("*") t 3)
           ("//pack" * nil () nil 2)
           ("//package/" * nil () nil 10)
           ("//package:" * nil () nil 10)
           ("//." nil nil () nil 0)
           ("//." t "//..." ("...") nil 2)
           ("//..." nil nil () nil 0)
           ("//..." t "//..." ("..." "...:") t 2)
           ("//...:" nil nil () nil 0)
           ("//...:" t "//...:" ("all" "all-targets" "*") nil 6)))
      (dolist (pattern (if (eq pattern '*) '(nil t) (list pattern)))
        (ert-info ((if pattern "yes" "no") :prefix "Pattern completion: ")
          (let* ((default-directory dir)
                 (table (bazel--target-completion-table pattern nil)))
            (ert-info ((prin1-to-string string) :prefix "Input: ")
              (should (equal (try-completion string table) try))
              (should (equal (all-completions string table) all))
              (should (eq (test-completion string table) test))
              (should (equal (completion-boundaries string table nil "suffix")
                             (cons bound 6))))))))
    ;; The test cases are of the form (STRING ONLY-TESTS TRY ALL TEST BOUND).
    ;; STRING is the input string.  ONLY-TESTS specifies whether to restrict the
    ;; search to test targets; if TEST-ONLY is ‘*’, try both with and without
    ;; this restriction.  TRY, ALL, and TEST are the expected results of
    ;; ‘try-completion’, ‘all-completions’, and ‘test-completion’, respectively.
    ;; BOUND is the expected prefix completion bound returned by
    ;; ‘completion-bounds’.
    (pcase-dolist
        (`(,string ,only-tests ,try ,all ,test ,bound)
         '(("" nil ""
            ("test" "foo_test" ":all" ":all-targets" ":*" "..." "//" "@") nil 0)
           ("" t ""
            ("foo_test" ":all" ":all-targets" ":*" "..." "//" "@") nil 0)
           ("te" nil "test" ("test") nil 0)
           ("te" t nil () nil 0)
           ("fo" * "foo_test" ("foo_test") nil 0)
           ("a" * nil () nil 0)
           (":" nil ":" ("test" "foo_test" "all" "all-targets" "*") nil 1)
           (":" t ":" ("foo_test" "all" "all-targets" "*") nil 1)
           (":f" * ":foo_test" ("foo_test") nil 1)
           (":te" nil ":test" ("test") nil 1)
           (":te" t nil () nil 1)
           (":test" nil t ("test") t 1)
           (":test" t nil () nil 1)
           (":a" * ":all" ("all" "all-targets") nil 1)))
      (dolist (only-tests (if (eq only-tests '*) '(nil t) (list only-tests)))
        (ert-info ((if only-tests "yes" "no") :prefix "Only tests: ")
          (let* ((default-directory dir)
                 (table (bazel--target-completion-table :pattern only-tests)))
            (ert-info ((prin1-to-string string) :prefix "Input: ")
              (should (equal (try-completion string table) try))
              (should (equal (all-completions string table) all))
              (should (eq (test-completion string table) test))
              (should (equal (completion-boundaries string table nil "suffix")
                             (cons bound 6))))))))))

(ert-deftest bazel--target-completion-table/subpackage ()
  "Test target completion in a subpackage without parent package."
  (bazel-test--with-workspace root "target-completion-package.org"
    ;; The test cases are of the form (DIR STRING TRY ALL TEST BOUND).  DIR is
    ;; the file name of the subdirectory of the workspace root (t stands for
    ;; both "" and "package").  STRING is the input string.  TRY, ALL, and TEST
    ;; are the expected results of ‘try-completion’, ‘all-completions’, and
    ;; ‘test-completion’, respectively.  BOUND is the expected prefix completion
    ;; bound returned by ‘completion-bounds’.
    (pcase-dolist
        (`(,dir ,string ,try ,all ,test ,bound)
         '(("" "" "" ("//" "@") nil 0)
           ("" "test" nil () nil 0)
           ("" "all" nil () nil 0)
           ("" "all-targets" nil () nil 0)
           ("" "*" nil () nil 0)
           ("" ":" nil () nil 0)
           ("" ":test" nil () nil 0)
           ("" ":all" nil () nil 0)
           ("" ":*" nil () nil 0)
           ("" ":all-targets" nil () nil 0)
           ("" "pack" nil () nil 0)
           ("" "package" nil () nil 0)
           ("" "package/" nil () nil 0)
           ("" "package/." "package/..." ("...") nil 8)
           ("" "package/..." "package/..." ("..." "...:") t 8)
           ("" "package/...:" "package/...:" ("all" "all-targets" "*") nil 12)
           ("" "package:" nil () nil 0)
           ("" "package:te" nil () nil 0)
           ("" "package:test" nil () nil 0)
           ("" "package:a" nil () nil 0)
           ("" "package:all" nil () nil 0)
           ("" "package:all-targets" nil () nil 0)
           ("" "package:*" nil () nil 0)
           ("package" "" ""
            ("test" ":all" ":all-targets" ":*" "..." "//" "@") nil 0)
           ("package" "te" "test" ("test") nil 0)
           ("package" "test" t ("test") t 0)
           ("package" "a" nil () nil 0)
           ("package" "all" nil () nil 0)
           ("package" ":" ":" ("test" "all" "all-targets" "*") nil 1)
           ("package" ":te" ":test" ("test") nil 1)
           ("package" ":test" t ("test") t 1)
           ("package" ":a" ":all" ("all" "all-targets") nil 1)
           ("package" ":all" ":all" ("all" "all-targets") t 1)
           ("package" ":all-targets" t ("all-targets") t 1)
           ("package" ":*" t ("*") t 1)
           (t "@" nil () nil 1)
           (t "@w" nil () nil 1)
           (t "/" "//" ("//") nil 0)
           (t "//" "//" (":" "package" "...") nil 2)
           (t "//:" nil () nil 3)
           (t "//:test" nil () nil 3)
           (t "//:all" nil () nil 3)
           (t "//:all-targets" nil () nil 3)
           (t "//:*" nil () nil 3)
           (t "//." "//..." ("...") nil 2)
           (t "//..." "//..." ("..." "...:") t 2)
           (t "//pack" "//package" ("package") nil 2)
           (t "//package" "//package" ("package") t 2)
           (t "//package/" "//package/..." ("...") nil 10)
           (t "//package/." "//package/..." ("...") nil 10)
           (t "//package/..." "//package/..." ("..." "...:") t 10)
           (t "//package/...:"
              "//package/...:" ("all" "all-targets" "*") nil 14)
           (t "//package:"
              "//package:" ("test" "all" "all-targets" "*") nil 10)
           (t "//package:te" "//package:test" ("test") nil 10)
           (t "//package:test" t ("test") t 10)
           (t "//package:a" "//package:all" ("all" "all-targets") nil 10)
           (t "//package:all" "//package:all" ("all" "all-targets") t 10)
           (t "//package:all-targets" t ("all-targets") t 10)
           (t "//package:*" t ("*") t 10)))
      (ert-info ((prin1-to-string string) :prefix "Input: ")
        (let ((dirs (cond ((stringp dir) (list dir))
                          ((eq dir t) '("" "package")))))
          (should (consp dirs))
          (dolist (dir dirs)
            (ert-info ((prin1-to-string dir) :prefix "Directory: ")
              (let* ((default-directory (file-name-as-directory
                                         (expand-file-name dir root)))
                     (table (bazel--target-completion-table :pattern nil)))
                (should (equal (try-completion string table) try))
                (should (equal (all-completions string table) all))
                (should (eq (test-completion string table) test))
                (should (equal (completion-boundaries string table nil "suffix")
                               (cons bound 6)))))))))))

(ert-deftest bazel--target-completion-table/subpackage-with-root ()
  "Test target completion in a subpackage that has a parent package."
  (bazel-test--with-workspace dir "target-completion-package-with-root.org"
    ;; The test cases are of the form (PACKAGE STRING TRY ALL TEST BOUND).
    ;; PACKAGE is the package name (t stands for both "" and "package").  STRING
    ;; is the input string.  TRY, ALL, and TEST are the expected results of
    ;; ‘try-completion’, ‘all-completions’, and ‘test-completion’, respectively.
    ;; BOUND is the expected prefix completion bound returned by
    ;; ‘completion-bounds’.
    (pcase-dolist
        (`(,package ,string ,try ,all ,test ,bound)
         '(("" "" "" (":all" ":all-targets" ":*" "package" "..." "//" "@")
            nil 0)
           ("" "test" nil () nil 0)
           ("" "all" nil () nil 0)
           ("" "all-targets" nil () nil 0)
           ("" "*" nil () nil 0)
           ("" ":" ":" ("all" "all-targets" "*") nil 1)
           ("" ":test" nil () nil 1)
           ("" ":all" ":all" ("all" "all-targets") t 1)
           ("" ":*" t ("*") t 1)
           ("" ":all-targets" t ("all-targets") t 1)
           ("" "pack" "package" ("package") nil 0)
           ("" "package" "package" ("package") t 0)
           ("" "package/" "package/..." ("...") nil 8)
           ("" "package/." "package/..." ("...") nil 8)
           ("" "package/..." "package/..." ("..." "...:") t 8)
           ("" "package/...:" "package/...:" ("all" "all-targets" "*") nil 12)
           ("" "package:" "package:" ("test" "all" "all-targets" "*") nil 8)
           ("" "package:te" "package:test" ("test") nil 8)
           ("" "package:test" t ("test") t 8)
           ("" "package:a" "package:all" ("all" "all-targets") nil 8)
           ("" "package:all" "package:all" ("all" "all-targets") t 8)
           ("" "package:all-targets" t ("all-targets") t 8)
           ("" "package:*" t ("*") t 8)
           ("package" "" ""
            ("test" ":all" ":all-targets" ":*" "..." "//" "@") nil 0)
           ("package" "te" "test" ("test") nil 0)
           ("package" "test" t ("test") t 0)
           ("package" "a" nil () nil 0)
           ("package" "all" nil () nil 0)
           ("package" ":" ":" ("test" "all" "all-targets" "*") nil 1)
           ("package" ":te" ":test" ("test") nil 1)
           ("package" ":test" t ("test") t 1)
           ("package" ":a" ":all" ("all" "all-targets") nil 1)
           ("package" ":all" ":all" ("all" "all-targets") t 1)
           ("package" ":all-targets" t ("all-targets") t 1)
           ("package" ":*" t ("*") t 1)
           (t "@" nil () nil 1)
           (t "@w" nil () nil 1)
           (t "/" "//" ("//") nil 0)
           (t "//" "//" (":" "package" "...") nil 2)
           (t "//:" "//:" ("all" "all-targets" "*") nil 3)
           (t "//:test" nil () nil 3)
           (t "//:all" "//:all" ("all" "all-targets") t 3)
           (t "//:all-targets" t ("all-targets") t 3)
           (t "//:*" t ("*") t 3)
           (t "//." "//..." ("...") nil 2)
           (t "//..." "//..." ("..." "...:") t 2)
           (t "//pack" "//package" ("package") nil 2)
           (t "//package" "//package" ("package") t 2)
           (t "//package/" "//package/..." ("...") nil 10)
           (t "//package/." "//package/..." ("...") nil 10)
           (t "//package/..." "//package/..." ("..." "...:") t 10)
           (t "//package/...:"
              "//package/...:" ("all" "all-targets" "*") nil 14)
           (t "//package:"
              "//package:" ("test" "all" "all-targets" "*") nil 10)
           (t "//package:te" "//package:test" ("test") nil 10)
           (t "//package:test" t ("test") t 10)
           (t "//package:a" "//package:all" ("all" "all-targets") nil 10)
           (t "//package:all" "//package:all" ("all" "all-targets") t 10)
           (t "//package:all-targets" t ("all-targets") t 10)
           (t "//package:*" t ("*") t 10)))
      (ert-info ((prin1-to-string string) :prefix "Input: ")
        (let ((packages (cond ((stringp package) (list package))
                              ((eq package t) '("" "package")))))
          (should (consp packages))
          (dolist (package packages)
            (ert-info ((prin1-to-string package) :prefix "Package: ")
              (let* ((default-directory (file-name-as-directory
                                         (expand-file-name package dir)))
                     (table (bazel--target-completion-table :pattern nil)))
                (should (equal (try-completion string table) try))
                (should (equal (all-completions string table) all))
                (should (eq (test-completion string table) test))
                (should (equal (completion-boundaries string table nil "suffix")
                               (cons bound 6)))))))))))

(ert-deftest bazel--target-completion-table/repository ()
  "Test repository name completion."
  (bazel-test--with-workspace dir "target-completion-repository.org"
    ;; The test cases are of the form (STRING TRY ALL TEST BOUND).  STRING is
    ;; the input string.  TRY, ALL, and TEST are the expected results of
    ;; ‘try-completion’, ‘all-completions’, and ‘test-completion’, respectively.
    ;; BOUND is the expected prefix completion bound returned by
    ;; ‘completion-bounds’.
    (pcase-dolist
        (`(,string ,try ,all ,test ,bound)
         '(("@" "@ext" ("ext") nil 1)
           ("@/" nil () nil 0)
           ("@//" nil () nil 0)
           ("@//:" nil () nil 0)
           ("@//:all" nil () nil 0)
           ("@//." "@//..." ("...") nil 3)
           ("@//..." "@//..." ("..." "...:") t 3)
           ("@//...:*" t ("*") t 7)
           ("@//m" nil () nil 0)
           ("@//main-pkg" nil () nil 0)
           ("@e" "@ext" ("ext") nil 1)
           ("@ext" t ("ext" "ext//") t 1)
           ("@ext/" "@ext//" ("//") nil 4)
           ("@ext//" "@ext//" (":" "ext-pkg" "...") nil 6)
           ("@ext//:" "@ext//:" ("all" "all-targets" "*") nil 7)
           ("@ext//:a" "@ext//:all" ("all" "all-targets") nil 7)
           ("@ext//:all" "@ext//:all" ("all" "all-targets") t 7)
           ("@ext//." "@ext//..." ("...") nil 6)
           ("@ext//..." "@ext//..." ("..." "...:") t 6)
           ("@ext//...:*" t ("*") t 10)
           ("@ext//e" "@ext//ext-pkg" ("ext-pkg") nil 6)
           ("@ext//ext-pkg" "@ext//ext-pkg" ("ext-pkg") t 6)
           ("@ext//ext-pkg/" "@ext//ext-pkg/..." ("...") nil 14)
           ("@ext//ext-pkg:" "@ext//ext-pkg:" ("all" "all-targets" "*") nil 14)
           ("@q" nil () nil 1)
           ("@qux" nil () nil 1)
           ("@qux//:" nil () nil 7)
           ("@qux//p" nil () nil 6)))
      (ert-info ((prin1-to-string string) :prefix "Input: ")
        (let* ((warning-minimum-level :debug)
               (warning-minimum-log-level :debug)
               (exec-path (list dir))
               (bazel-command '("bazel.mock"))
               (default-directory dir)
               (table (bazel--target-completion-table :pattern nil)))
          (should (equal (try-completion string table) try))
          (should (equal (all-completions string table) all))
          (should (eq (test-completion string table) test))
          (should (equal (completion-boundaries string table nil "suffix")
                         (cons bound 6))))))))

(ert-deftest bazel--target-completion-table/subdirectory ()
  "Test target completion in a subdirectory that’s not a package."
  (bazel-test--with-workspace root "target-completion-subdir.org"
    ;; The test cases are of the form (DIR STRING TRY ALL TEST BOUND).  DIR is
    ;; the file name of the subdirectory of the workspace root (t stands for
    ;; both "" and "dir").  STRING is the input string.  TRY, ALL, and TEST are
    ;; the expected results of ‘try-completion’, ‘all-completions’, and
    ;; ‘test-completion’, respectively.  BOUND is the expected prefix completion
    ;; bound returned by ‘completion-bounds’.
    (pcase-dolist
        (`(,dir ,string ,try ,all ,test ,bound)
         '(("" "" "" ("test" "//" "@") nil 0)
           ("" "test" t ("test") t 0)
           ("" "all" nil () nil 0)
           ("" "all-targets" nil () nil 0)
           ("" "*" nil () nil 0)
           ("" ":" ":test" ("test") nil 1)
           ("" ":test" t ("test") t 1)
           ("" ":all" nil () nil 1)
           ("" ":*" nil () nil 1)
           ("" ":all-targets" nil () nil 1)
           ("" "di" nil () nil 0)
           ("" "dir" nil () nil 0)
           ("" "dir/" nil () nil 0)
           ("" "dir/." nil () nil 0)
           ("" "dir/..." nil () nil 0)
           ("" "dir/...:" nil () nil 0)
           ("" ":dir/" nil () nil 1)
           ("" ":dir/te" nil () nil 1)
           ("" ":dir/test.cc" nil () nil 1)
           ("" ":dir/a" nil () nil 1)
           ("" ":dir/all" nil () nil 1)
           ("" ":dir/all-targets" nil () nil 1)
           ("" ":dir/*" nil () nil 1)
           ("dir" "" "" ("//" "@") nil 0)
           ("dir" "te" nil () nil 0)
           ("dir" "test" nil () nil 0)
           ("dir" "test.cc" nil () nil 0)
           ("dir" "a" nil () nil 0)
           ("dir" "all" nil () nil 0)
           ("dir" ":" nil () nil 0)
           ("dir" ":te" nil () nil 0)
           ("dir" ":test" nil () nil 0)
           ("dir" ":test.cc" nil () nil 0)
           ("dir" ":a" nil () nil 0)
           ("dir" ":all" nil () nil 0)
           ("dir" ":all-targets" nil () nil 0)
           ("dir" ":*" nil () nil 0)
           (t "@" nil () nil 1)
           (t "@w" nil () nil 1)
           (t "/" "//" ("//") nil 0)
           (t "//" "//" (":" "dir") nil 2)
           (t "//:" "//:test" ("test") nil 3)
           (t "//:test" t ("test") t 3)
           (t "//:all" nil () nil 3)
           (t "//:all-targets" nil () nil 3)
           (t "//:*" nil () nil 3)
           (t "//." nil () nil 0)
           (t "//..." nil () nil 0)
           (t "//foo" nil () nil 2)
           (t "//dir" "//dir" ("dir") t 2)
           (t "//dir/" nil () nil 6)
           (t "//dir/." nil () nil 0)
           (t "//dir/..." nil () nil 0)
           (t "//dir/...:" nil () nil 0)
           (t "//dir/te" nil () nil 6)
           (t "//:dir/" nil () nil 3)
           (t "//:dir/test" nil () nil 3)
           (t "//:dir/test.cc" nil () nil 3)
           (t "//:dir/a" nil () nil 3)
           (t "//:dir/all" nil () nil 3)
           (t "//:dir/all-targets" nil () nil 3)
           (t "//:dir/*" nil () nil 3)))
      (ert-info ((prin1-to-string string) :prefix "Input: ")
        (dolist (dir (if (eq dir t) '("" "dir") (list dir)))
          (ert-info ((prin1-to-string dir) :prefix "Directory: ")
            (let* ((default-directory (file-name-as-directory
                                       (expand-file-name dir root)))
                   (table (bazel--target-completion-table nil nil)))
              (should (equal (try-completion string table) try))
              (should (equal (all-completions string table) all))
              (should (eq (test-completion string table) test))
              (should (equal (completion-boundaries string table nil "suffix")
                             (cons bound 6))))))))))

(ert-deftest bazel-mode/which-function ()
  "Verify ‘which-function’ and ‘add-log-current-defun’ in ‘bazel-mode’."
  (bazel-test--with-workspace dir "which-function.org"
    (pcase-dolist (`(,file . ,cases)
                   '(("BUILD"
                      ("name = \"lib\"" "lib")
                      ("aaa.cc" "lib")
                      ("name = \"bin\"" "bin")
                      ("//pkg:lib" "bin"))
                     ("defs.bzl"
                      ("# Comment" nil)
                      ("    name = " nil)
                      ("in_foo = 1" "foo")
                      ;; For inner functions the result depends on the Emacs
                      ;; version.
                      ("in_inner = 1" "foo.inner" "inner")
                      ("in_foo = 2" "foo"))))
      (ert-with-test-buffer (:name file)
        (bazel-test--visit dir file)
        (normal-mode)
        (let ((case-fold-search nil)
              (search-spaces-regexp nil))
          (pcase-dolist (`(,search-string . ,expected-names) cases)
            (ert-info ((format "Search string: %s" search-string))
              (goto-char (point-min))
              (search-forward search-string)
              (let ((begin (match-beginning 0))
                    (end (match-end 0)))
                (pcase-dolist (`(,symbol ,position)
                               `((begin ,begin)
                                 (end ,end)
                                 (middle ,(/ (+ begin end) 2))))
                  (ert-info ((format "Location: %s" symbol))
                    (goto-char position)
                    (should (member (add-log-current-defun) expected-names))
                    (should (member (which-function) expected-names))))))))))))

(ert-deftest bazel-build ()
  (cl-letf* ((commands ())
             ((symbol-function #'compile)
              (lambda (command &optional _comint)
                (push command commands))))
    (bazel-build "//foo:bar")
    (should (equal commands '("bazel build -- //foo\\:bar")))))

(ert-deftest bazel-run/options ()
  (cl-letf* ((commands ())
             ((symbol-function #'compile)
              (lambda (command &optional _comint)
                (push command commands)))
             (bazel-command-options '("--tool_tag=emacs")))
    (bazel-run "//foo:bar")
    (should (equal commands '("bazel run --tool_tag\\=emacs -- //foo\\:bar")))))

(ert-deftest bazel-compile-current-file ()
  "Test for ‘bazel-compile-current-file’."
  (bazel-test--with-workspace dir nil
    (write-region "" nil (expand-file-name "BUILD" dir))
    (make-directory (expand-file-name "package" dir))
    (write-region "" nil (expand-file-name "package/BUILD" dir))
    (write-region "" nil (expand-file-name "package/test.cc" dir))
    (ert-with-test-buffer (:name "test.cc")
      (bazel-test--visit dir "package/test.cc")
      (pcase-dolist
          (`(,default-directory ,want-commands)
           `((,dir
              ("/invalid/bazel build --compile_one_dependency -- package/test.cc"))
             (,(expand-file-name "package" dir)
              ("/invalid/bazel build --compile_one_dependency -- test.cc"))))
        (cl-letf* ((got-commands ())
                   ((symbol-function #'compile)
                    (lambda (command &optional _comint)
                      (push command got-commands))))
          (bazel-compile-current-file)
          (should (equal got-commands want-commands)))))))

(ert-deftest bazel-completion-at-point ()
  "Test for ‘completion-at-point’ in ‘bazel-mode’."
  (bazel-test--with-workspace dir "completion-at-point.org"
    (ert-with-test-buffer (:name "BUILD")
      (bazel-test--visit dir "BUILD")
      (bazel-build-mode)
      (let* ((case-fold-search nil)
             (search-spaces-regexp nil)
             (got-args ())
             (completion-in-region-function
              (lambda (start end collection predicate)
                (push (list start end collection predicate) got-args))))
        (ert-info ("outside of a label")
          (goto-char (point-min))
          (completion-at-point)
          (should-not got-args))
        (ert-info ("within a label")
          (re-search-forward
           (rx bol (+ blank) "deps = [\"" (group "//:l") (group "i") "\"]"))
          (let ((want-begin (match-beginning 1))
                (want-end (match-end 2))
                (point (match-beginning 2))
                (string (match-string-no-properties 1))
                (suffix (match-string-no-properties 2)))
            (goto-char point)
            (completion-at-point)
            (pcase got-args
              (`((,begin ,end ,collection nil))
               (should (integer-or-marker-p begin))
               (should (integer-or-marker-p end))
               (should (= begin want-begin))
               (should (= end want-end))
               (should (equal (try-completion string collection) "//:lib"))
               (should (equal (all-completions string collection) '("lib")))
               (should (equal
                        (completion-boundaries string collection nil suffix)
                        '(3 . 1)))
               (pcase-exhaustive (completion-metadata string collection nil)
                 (`(metadata . ,(map category annotation-function))
                  (should (eq category 'bazel-target))
                  (should (functionp annotation-function))
                  (should (equal (funcall annotation-function
                                          (try-completion string collection))
                                 " (cc_library)")))))
              (_ (ert-fail (format "Unexpected arguments %S" got-args))))))))))

(ert-deftest bazel-mode/completion-at-point/remote ()
  "Test for ‘completion-at-point’ in ‘bazel-mode’ if the file is remote."
  (bazel-test--with-workspace local-ws "completion-at-point.org"
    (let ((tramp-histfile-override t))
      (should (file-remote-p ert-remote-temporary-file-directory))
      (ert-with-temp-directory remote-ws
        :prefix ert-remote-temporary-file-directory
        (should (file-remote-p remote-ws))
        (dolist (file '("MODULE.bazel" "BUILD"))
          (copy-file (expand-file-name file local-ws) remote-ws))
        (ert-with-test-buffer (:name "BUILD")
          (bazel-test--visit remote-ws "BUILD")
          (bazel-build-mode)
          (pcase-dolist (`(,pattern ,try ,all)
                         `((,(rx bol (+ blank) "deps = [\""
                                 (group "//:l") (group "i") "\"]")
                            ;; Because the file is remote and ‘non-essential’ is
                            ;; t, we should run into the path where completion
                            ;; bails out to avoid disk access.
                            nil nil)
                           (,(rx bol (+ blank) "deps = [\""
                                 (group ":l") (group) "\"]")
                            ;; Even for remote files, completion at point should
                            ;; find targets defined within the same file.
                            ":lib" ("lib"))))
            (ert-info (pattern :prefix "Search pattern: ")
              (let* ((case-fold-search nil)
                     (search-spaces-regexp nil)
                     (non-essential t)
                     (got-args ())
                     (completion-in-region-function
                      (lambda (start end collection predicate)
                        (push (list start end collection predicate) got-args))))
                (re-search-forward pattern)
                (let ((want-begin (match-beginning 1))
                      (want-end (match-end 2))
                      (point (match-beginning 2))
                      (string (match-string-no-properties 1)))
                  (goto-char point)
                  (completion-at-point)
                  (pcase got-args
                    (`((,begin ,end ,collection nil))
                     (should (integer-or-marker-p begin))
                     (should (integer-or-marker-p end))
                     (should (= begin want-begin))
                     (should (= end want-end))
                     (should (equal (try-completion string collection) try))
                     (should (equal (all-completions string collection) all)))
                    (_
                     (ert-fail
                      (format "Unexpected arguments %S" got-args)))))))))))))

(ert-deftest bazel-test-at-point ()
  (bazel-test--with-workspace dir "test-at-point-elisp.org"
    (ert-with-test-buffer (:name "foo.el")
      (bazel-test--visit dir "foo.el")
      (emacs-lisp-mode)
      (let ((case-fold-search nil)
            (search-spaces-regexp nil))
        (re-search-forward (rx bol "(ert-deftest foo/not-really-a-test ()"))
        ;; Point is on a test case, but the consuming target is not a test rule.
        (should-error (bazel-test-at-point) :type 'user-error)))
    (ert-with-test-buffer (:name "foo-test.el")
      (bazel-test--visit dir "foo-test.el")
      (emacs-lisp-mode)
      (cl-letf* ((case-fold-search nil)
                 (search-spaces-regexp nil)
                 (commands ())
                 ((symbol-function #'compile)
                  (lambda (command &optional _comint)
                    (push command commands))))
        (should-error (ert-simulate-command '(bazel-test-at-point))
                      :type 'user-error)
        (re-search-forward (rx bol "(ert-deftest foo/test ()"))
        (ert-simulate-command '(bazel-test-at-point))
        (should
         (equal commands
                '("/invalid/bazel test --test_filter\\=foo/test -- //\\:foo_test")))))))

(ert-deftest bazel-test-at-point/python-mode ()
  "Test ‘bazel-test-at-point’ in ‘python-mode’."
  (bazel-test--with-workspace dir "test-at-point-python.org"
    (ert-with-test-buffer (:name "py_test.py")
      (bazel-test--visit dir "py_test.py")
      (python-mode)
      (cl-letf* ((case-fold-search nil)
                 (search-spaces-regexp nil)
                 (commands ())
                 ((symbol-function #'compile)
                  (lambda (command &optional _comint)
                    (push command commands))))
        (should-error (ert-simulate-command '(bazel-test-at-point))
                      :type 'user-error)
        (search-forward "# Test case class")
        (ert-simulate-command '(bazel-test-at-point))
        (search-forward "# Test method")
        (ert-simulate-command '(bazel-test-at-point))
        (should
         (equal (reverse commands)
                '("/invalid/bazel test --test_filter\\=MyTest -- //\\:py_test"
                  "/invalid/bazel test --test_filter\\=MyTest.testFoo -- //\\:py_test")))))))

(ert-deftest bazel-test-at-point/c++-mode ()
  "Test ‘bazel-test-at-point’ in ‘c++-mode’."
  (bazel-test--with-workspace dir "test-at-point-c++.org"
    (ert-with-test-buffer (:name "cc_test.cc")
      (bazel-test--visit dir "cc_test.cc")
      (c++-mode)
      (cl-letf* ((case-fold-search nil)
                 (search-spaces-regexp nil)
                 (commands ())
                 ((symbol-function #'compile)
                  (lambda (command &optional _comint)
                    (push command commands))))
        (should-error (ert-simulate-command '(bazel-test-at-point))
                      :type 'user-error)
        (search-forward "EXPECT_EQ(1, 2)")
        (ert-simulate-command '(bazel-test-at-point))
        (search-forward "EXPECT_EQ(4, 5)")
        (ert-simulate-command '(bazel-test-at-point))
        (should
         (equal (reverse commands)
                '("/invalid/bazel test --test_filter\\=FooTest.Bar -- //\\:cc_test"
                  "/invalid/bazel test --test_filter\\=BazTest.Qux -- //\\:cc_test")))))))

(ert-deftest bazel-test-at-point/go-mode ()
  "Test ‘bazel-test-at-point’ in ‘go-mode’."
  (bazel-test--with-workspace dir "test-at-point-go.org"
    (ert-with-test-buffer (:name "go_test.go")
      (bazel-test--visit dir "go_test.go")
      (go-mode)
      (cl-letf* ((case-fold-search nil)
                 (search-spaces-regexp nil)
                 (commands ())
                 ((symbol-function #'compile)
                  (lambda (command &optional _comint)
                    (push command commands))))
        (should-error (ert-simulate-command '(bazel-test-at-point))
                      :type 'user-error)
        (search-forward "t.Error(")
        (ert-simulate-command '(bazel-test-at-point))
        (search-forward "b.Error(")
        (ert-simulate-command '(bazel-test-at-point))
        (should
         (equal (reverse commands)
                '("/invalid/bazel test --test_filter\\=\\^\\\\QTest\\\\E\\$ -- //\\:go_test"
                  "/invalid/bazel test --test_filter\\=\\^\\\\QBenchmarkFoo_Bar\\\\E\\$ -- //\\:go_test")))))))

(ert-deftest bazel-test-at-point-functions ()
  "Test that ‘which-function’ is at the end of ‘bazel-test-at-point-functions’."
  (let ((bazel-test-at-point-functions bazel-test-at-point-functions)
        (which-func-functions
         (list (lambda () (ert-fail "‘which-function’ has been called")))))
    (add-hook 'bazel-test-at-point-functions (lambda () "foobar") 50)
    (should (equal
             (run-hook-with-args-until-success 'bazel-test-at-point-functions)
             "foobar"))))

(ert-deftest bazel-buildifier/success ()
  (bazel-test--with-workspace dir nil
    (let ((bazel-buildifier-command bazel-test--log)
          (case-fold-search nil)
          (args-file (expand-file-name "args" dir))
          (status-file (expand-file-name "status" dir))
          (stderr-file (expand-file-name "stderr" dir)))
      (with-environment-variables
          (("LOG_PROGRAM" (file-name-unquote bazel-test--buildifier))
           ("LOG_ARGS_FILE" (file-name-unquote args-file))
           ("LOG_STATUS_FILE" (file-name-unquote status-file))
           ("LOG_STDERR_FILE" (file-name-unquote stderr-file)))
        (pcase-dolist (`(,type . ,args)
                       '((nil "-type=bzl")
                         (workspace "-type=workspace")
                         (default "-type=default")))
          (ert-info ((symbol-name type) :prefix "Explicit type: ")
            (ert-with-test-buffer (:name "input")
              (insert "FOO='bar'")
              (bazel-starlark-mode)
              (bazel-buildifier type)
              (should (equal (buffer-string) "FOO = \"bar\"\n")))
            (pcase-dolist
                (`(,file ,want)
                 `((,args-file ,(rx bos (literal (string-join args "\n")) eol))
                   (,status-file ,(rx bos "0" eos))
                   (,stderr-file ,(rx bos eos))))
              (ert-with-test-buffer (:name file)
                (insert-file-contents file)
                (ert-info ((buffer-string) :prefix "Contents: ")
                  (should (looking-at-p want)))))))))))

(ert-deftest bazel-buildifier/failure ()
  (bazel-test--with-workspace dir "buildifier.org"
    (let ((bazel-buildifier-command bazel-test--buildifier)
          (temp-buffers nil))
      (ert-with-test-buffer (:name "BUILD")
        (bazel-test--visit dir "pkg/BUILD")
        (bazel-starlark-mode)
        (let ((tick-before (buffer-modified-tick))
              (temp-buffer-window-show-hook
               (list (lambda () (push (current-buffer) temp-buffers)))))
          (bazel-buildifier)
          (should (equal (buffer-string)  ; no change
                         "load(\"@rules_cc//cc:cc_library.bzl\", \"cc_library\")

cc_library(
"))
          (should (eql (buffer-modified-tick) tick-before))))
      (should (length= temp-buffers 1))
      (with-current-buffer (car temp-buffers)
        (ert-info ("Error buffer")
          (should (file-equal-p default-directory dir))
          (pcase-exhaustive (buffer-string)
            ((rx bos
                 "Running Buildifier in directory " (+ nonl) "\n\n"
                 (let command (+ nonl)) " -path=pkg/BUILD -type=bzl -- "
                 (let temp-file (+ nonl)) ?\n
                 "pkg/BUILD:5:1: syntax error
pkg/BUILD # reformat

Process buildifier exited abnormally with code 1
" eos)
             (should (file-equal-p command bazel-buildifier-command))
             (should (file-regular-p temp-file)))))))))

(ert-deftest bazel-buildifier-before-save ()
  (bazel-test--with-workspace dir nil
    (let ((input-file (expand-file-name "input" dir))
          (marker-file (expand-file-name "ok" dir))
          (bazel-buildifier-command bazel-test--log))
      (with-environment-variables
          (("LOG_PROGRAM" (file-name-unquote bazel-test--buildifier))
           ("LOG_ARGS_FILE" null-device)
           ("LOG_STATUS_FILE" (file-name-unquote marker-file))
           ("LOG_STDERR_FILE" null-device))
        (pcase-dolist (`(,bazel-buildifier-before-save ,expected)
                       '((nil "FOO='bar'\n") (t "FOO = \"bar\"\n")))
          (ert-info ((symbol-name bazel-buildifier-before-save)
                     :prefix "Value of ‘bazel-buildifier-before-save’: ")
            (write-region "" nil input-file nil nil nil 'excl)
            (delete-file marker-file)
            (ert-with-test-buffer (:name input-file)
              (bazel-test--visit dir input-file)
              (bazel-starlark-mode)
              (insert "FOO='bar'\n")
              (should (buffer-modified-p))
              (save-buffer)
              (should-not (buffer-modified-p))
              (should (equal (buffer-string) expected)))
            (should (eq bazel-buildifier-before-save
                        (file-exists-p marker-file)))
            (delete-file input-file)))))))

(ert-deftest bazel-insert-dependency ()
  (skip-unless (executable-find vc-git-program))
  (bazel-test--with-workspace dir "insert-dependency.org"
    (let ((expected (ert-with-test-buffer (:name "expected")
                      (insert-file-contents
                       (expand-file-name "MODULE.bazel.expected" dir))
                      (buffer-string)))
          (completing-read-function
           (lambda (_prompt collection &rest _args)
             (should (seq-set-equal-p (hash-table-keys collection)
                                      '("abseil-cpp" "abseil-py")))
             ;; Pretend that the user has typed ‘abseil-py’.
             "abseil-py"))
          (bazel--central-registry-url (bazel-test--fake-registry dir)))
      ;; Test with and without prompting.
      (dolist (command '((bazel-insert-dependency)
                         (bazel-insert-dependency "abseil-py")))
        (ert-info ((prin1-to-string command) :prefix "Command: ")
          (ert-with-test-buffer (:name "Output")
            (bazel-module-mode)
            (ert-simulate-command command)
            (should (equal (buffer-string) expected))))))))

(ert-deftest bazel-insert-http-archive ()
  (bazel-test--with-workspace dir "http-archive.org"
    (let ((actual
           (ert-with-test-buffer (:name "Actual")
             (bazel-workspace-mode)
             (ert-simulate-command '(bazel-insert-http-archive
                                     "https://example.example/archive.tar"))
             (buffer-substring-no-properties (point-min) (point-max))))
          (expected
           (ert-with-test-buffer (:name "Expected")
             (insert-file-contents
              (expand-file-name "WORKSPACE.expected" dir))
             ;; We don’t expect a trailing newline.
             (goto-char (point-max))
             (skip-chars-backward "\n")
             (buffer-substring-no-properties (point-min) (point)))))
      (should (equal actual expected)))))

(ert-deftest bazelrc-ffap ()
  (bazel-test--with-workspace dir "bazelrc.org"
    (ert-with-test-buffer (:name ".bazelrc")
      (bazel-test--visit dir ".bazelrc")
      (bazelrc-mode)
      (let ((case-fold-search nil)
            (search-spaces-regexp nil))
        (should (derived-mode-p 'bazelrc-mode))
        (search-forward "import %workspace%/")
        (let ((file-at-point (ffap-file-at-point)))
          (should (stringp file-at-point))
          (should (file-equal-p file-at-point
                                (expand-file-name "other.bazelrc" dir))))))))

(ert-deftest bazel-find-build-file ()
  (bazel-test--with-workspace dir nil
    (dolist (file '("BUILD"
                    "a/MODULE.bazel"
                    "a/b/BUILD.bazel"
                    "a/b/BUILD"
                    "a/b/c/BUILD"
                    "a/b/c/d/BUILD.bazel"
                    "a/b/c/d/e/BUILD"))
      (cl-callf expand-file-name file dir)
      (make-directory (file-name-directory file) :parents)
      (write-region "" nil file nil nil nil 'excl))
    ;; CASE is a pair (FILE EXPECTED), where FILE is the current file and
    ;; EXPECTED is the name of the BUILD file to find.
    (pcase-dolist (`(,parent ,expected)
                   '(("" "BUILD")
                     ("a" "a/BUILD.bazel")
                     ("a/b" "a/b/BUILD.bazel")
                     ("a/b/c" "a/b/c/BUILD")
                     ("a/b/c/d" "a/b/c/d/BUILD.bazel")
                     ("a/b/c/d/e" "a/b/c/d/e/BUILD")
                     ("a/b/c/d/e/f" "a/b/c/d/e/BUILD")
                     ("z" "BUILD")
                     ("a/b/z" "a/b/BUILD.bazel")))
      (ert-info (parent :prefix "Parent directory: ")
        (ert-with-test-buffer (:name "test.cc")
          (let ((buffer-file-name
                 (expand-file-name "test.cc" (expand-file-name parent dir))))
            (bazel-test--with-buffers
              (ert-simulate-command '(bazel-find-build-file))
              (should buffer-file-name)
              (should (equal buffer-file-name
                             (expand-file-name expected dir))))))))))

(ert-deftest bazel-find-build-file/nonexisting ()
  (bazel-test--with-workspace root nil
    (dolist (package '("" "pkg"))
      (ert-info (package :prefix "Package: ")
        (ert-with-test-buffer (:name package)
          (let* ((dir (file-name-as-directory (expand-file-name package root)))
                 (buffer-file-name (expand-file-name "test.cc" dir)))
            (make-directory dir :parents)
            (bazel-test--with-buffers
              (ert-simulate-command '(bazel-find-build-file))
              (should buffer-file-name)
              (should-not (file-exists-p buffer-file-name))
              (should (equal buffer-file-name
                             (expand-file-name "BUILD.bazel" dir))))))))))

(ert-deftest bazel-find-workspace-file ()
  (bazel-test--with-workspace dir nil
    (dolist (file '("WORKSPACE"
                    "a/b/WORKSPACE.bazel"
                    "a/b/WORKSPACE"
                    "a/b/c/WORKSPACE"
                    "a/b/c/d/WORKSPACE.bazel"
                    "a/b/c/d/e/WORKSPACE"))
      (cl-callf expand-file-name file dir)
      (make-directory (file-name-directory file) :parents)
      (write-region "" nil file nil nil nil 'excl))
    ;; CASE is a pair (FILE EXPECTED), where FILE is the current file and
    ;; EXPECTED is the name of the WORKSPACE file to find.
    (pcase-dolist (`(,parent ,expected)
                   '(("" "WORKSPACE")
                     ("a" "WORKSPACE")
                     ("a/b" "a/b/WORKSPACE.bazel")
                     ("a/b/c" "a/b/c/WORKSPACE")
                     ("a/b/c/d" "a/b/c/d/WORKSPACE.bazel")
                     ("a/b/c/d/e" "a/b/c/d/e/WORKSPACE")
                     ("a/b/c/d/e/f" "a/b/c/d/e/WORKSPACE")
                     ("z" "WORKSPACE")
                     ("a/b/z" "a/b/WORKSPACE.bazel")))
      (ert-info (parent :prefix "Parent directory: ")
        (ert-with-test-buffer (:name parent)
          (let ((buffer-file-name
                 (expand-file-name "test.cc" (expand-file-name parent dir))))
            (bazel-test--with-buffers
              (ert-simulate-command '(bazel-find-workspace-file))
              (should buffer-file-name)
              (should (file-equal-p buffer-file-name
                                    (expand-file-name expected dir))))))))))

(ert-deftest bazel-find-workspace-file/nonexisting ()
  (bazel-test--with-workspace root nil
    (dolist (package '("" "pkg"))
      (ert-info (package :prefix "Package: ")
        (ert-with-test-buffer (:name package)
          (let* ((dir (file-name-as-directory (expand-file-name package root)))
                 (buffer-file-name (expand-file-name "test.cc" dir)))
            (make-directory dir :parents)
            (bazel-test--with-buffers
              (ert-simulate-command '(bazel-find-workspace-file))
              (should buffer-file-name)
              (should-not (file-exists-p buffer-file-name))
              (should (equal buffer-file-name
                             (expand-file-name "WORKSPACE.bazel" root))))))))))

(ert-deftest bazel-find-module-file ()
  (bazel-test--with-workspace dir nil
    (let ((expected (expand-file-name "MODULE.bazel" dir)))
      (dolist (parent '("" "dir"))
        (ert-info (parent :prefix "Parent directory: ")
          (ert-with-test-buffer (:name parent)
            (let ((buffer-file-name
                   (expand-file-name "test.cc" (expand-file-name parent dir))))
              (bazel-test--with-buffers
                (ert-simulate-command '(bazel-find-module-file))
                (should buffer-file-name)
                (should (file-equal-p buffer-file-name expected))))))))))

(ert-deftest bazel-find-repo-file ()
  (bazel-test--with-workspace dir nil
    (let ((expected (expand-file-name "REPO.bazel" dir)))
      (make-empty-file expected)
      (dolist (parent '("" "dir"))
        (ert-info (parent :prefix "Parent directory: ")
          (ert-with-test-buffer (:name parent)
            (let ((buffer-file-name (file-name-concat dir parent "test.cc")))
              (bazel-test--with-buffers
                (ert-simulate-command '(bazel-find-repo-file))
                (should buffer-file-name)
                (should (file-equal-p buffer-file-name expected))))))))))

(ert-deftest bazel-find-repo-file/nonexisting ()
  (bazel-test--with-workspace root nil
    (dolist (package '("" "pkg"))
      (ert-info (package :prefix "Package: ")
        (ert-with-test-buffer (:name package)
          (let* ((dir (file-name-as-directory (expand-file-name package root)))
                 (buffer-file-name (expand-file-name "test.cc" dir)))
            (make-directory dir :parents)
            (bazel-test--with-buffers
              (ert-simulate-command '(bazel-find-repo-file))
              (should buffer-file-name)
              (should-not (file-exists-p buffer-file-name))
              (should (equal buffer-file-name
                             (expand-file-name "REPO.bazel" root))))))))))

(ert-deftest bazel-test/completion ()
  "Test completion for ‘bazel-test’."
  (bazel-test--with-workspace dir "target-completion-root.org"
    (ert-with-test-buffer (:name "foo_test.py")
      (bazel-test--visit dir "foo_test.py")
      (cl-letf* ((completing-read-args ())
                 (completing-read-function
                  (lambda (&rest args)
                    (push args completing-read-args)
                    ":test"))
                 (compile-commands ())
                 ((symbol-function #'compile)
                  (lambda (command &optional _comint)
                    (push command compile-commands))))
        (call-interactively #'bazel-test)
        (pcase completing-read-args
          (`(("Test target (default //:foo_test): " ,_ nil nil nil
              bazel-target-history "//:foo_test" nil)))
          (_ (ert-fail (list "Invalid arguments to ‘completing-read’"
                             completing-read-args))))
        (should (equal compile-commands
                       '("/invalid/bazel test -- \\:test")))))))

(ert-deftest bazel-fix-visibility ()
  (bazel-test--with-workspace workspace "fix-visibility.org"
    (cl-letf* ((commands ())
               ((symbol-function #'process-file)
                (lambda (program &optional _infile _buffer _display &rest args)
                  (push (cons program args) commands)
                  0)))
      (ert-with-test-buffer (:name "Bazel output")
        (bazel-test--visit workspace "bazel.out")
        (let ((bazel-fix-visibility t)
              (default-directory (expand-file-name "lib/" workspace)))
          (run-hook-with-args 'compilation-finish-functions
                              (current-buffer)
                              "exited abnormally with code 1\n")))
      (should
       (equal
        (nreverse commands)
        '(("buildozer" "--" "add visibility //:__pkg__" "//lib:lib")
          ("buildozer" "--" "add visibility //:__pkg__" "//lib:alias")))))))

(ert-deftest bazel/set-auto-mode ()
  "Test that ‘set-auto-mode’ finds the expected modes."
  (ert-with-test-buffer ()
    (pcase-dolist (`(,file ,mode)
                   '(("BUILD" bazel-build-mode)
                     ("BUILD.bazel" bazel-build-mode)
                     ("WORKSPACE" bazel-workspace-mode)
                     ("WORKSPACE.bazel" bazel-workspace-mode)
                     ("MODULE.bazel" bazel-module-mode)
                     ("deps.MODULE.bazel" bazel-module-mode)
                     ("MODULE.bazel.lock" js-json-mode)
                     ("REPO.bazel" bazel-repo-mode)
                     ("VENDOR.bazel" bazel-vendor-mode)
                     ("def.bzl" bazel-starlark-mode)
                     (".bazelrc" bazelrc-mode)
                     (".bazelignore" bazelignore-mode)))
      (ert-info (file :prefix "File name: ")
        (let ((enable-local-variables nil)
              (auto-mode-case-fold nil)
              (buffer-file-name (expand-file-name file)))
          (set-auto-mode)
          (should (eq major-mode mode)))))))

(ert-deftest bazel-central-registry-mode ()
  (skip-unless (executable-find vc-git-program))
  (bazel-test--with-workspace dir nil
    (let ((bazel--central-registry-url (bazel-test--fake-registry dir)))
      (ert-with-test-buffer (:name "BCR table")
        (bazel-central-registry-mode)
        (tabulated-list-print)
        (pcase-dolist (`(,id ,entry ,url)
                       '(("abseil-cpp"
                          ["abseil-cpp" "20260526.0"]
                          "https://registry.bazel.build/modules/abseil-cpp")
                         ("abseil-py"
                          ["abseil-py" "2.1.0"]
                          "https://registry.bazel.build/modules/abseil-py")))
          (ert-info ((number-to-string (line-number-at-pos)) :prefix "Line: ")
            (should (equal (tabulated-list-get-id) id))
            (should (equal (tabulated-list-get-entry) entry))
            (let* ((urls ())
                   (browse-url-browser-function (lambda (url &rest _args)
                                                  (push url urls))))
              (ert-simulate-command '(bazel-central-registry-visit-module))
              (should (equal urls (list url))))
            (forward-line)))))))

(ert-deftest bazel-clear-caches ()
  ;; Normally, the results of ‘bazel-clear-caches’ are unobservable.  We only
  ;; call it here to ensure that calling it doesn’t signal an error.
  (bazel-clear-caches))

(ert-deftest bazel-find-package-dir/no-package ()
  (bazel-test--with-workspace dir nil
    (ert-with-test-buffer (:name "MODULE.bazel")
      (bazel-test--visit dir "MODULE.bazel")
      (should-error (ert-simulate-command '(bazel-find-package-dir))
                    :type 'user-error))))

(ert-deftest bazel-find-package-dir/root-dir ()
  (bazel-test--with-workspace dir nil
    (make-empty-file (expand-file-name "BUILD" dir))
    (ert-with-test-buffer (:name "MODULE.bazel")
      (bazel-test--visit dir "MODULE.bazel")
      (ert-simulate-command '(bazel-find-package-dir))
      (should (derived-mode-p #'dired-mode))
      (should (file-equal-p default-directory dir)))))

(ert-deftest bazel-find-package-dir/subdir ()
  (bazel-test--with-workspace dir nil
    (make-empty-file (expand-file-name "BUILD" dir))
    (let ((file (expand-file-name "subdir/file" dir)))
      (make-empty-file file :parents)
      (ert-with-test-buffer (:name file)
        (insert-file-contents file :visit)
        (ert-simulate-command '(bazel-find-package-dir))
        (should (derived-mode-p #'dired-mode))
        (should (file-equal-p default-directory dir))))))

(ert-deftest bazel-find-repo-root/no-repo ()
  (ert-with-temp-directory dir
    (let ((file (expand-file-name "BUILD" dir)))
      (make-empty-file file)
      (ert-with-test-buffer (:name file)
        (insert-file-contents file :visit)
        (should-error (ert-simulate-command '(bazel-find-repo-root))
                      :type 'user-error)))))

(ert-deftest bazel-find-repo-root/root-dir ()
  (bazel-test--with-workspace dir nil
    (ert-with-test-buffer (:name "MODULE.bazel")
      (bazel-test--visit dir "MODULE.bazel")
      (ert-simulate-command '(bazel-find-repo-root))
      (should (derived-mode-p #'dired-mode))
      (should (file-equal-p default-directory dir)))))

(ert-deftest bazel-find-repo-root/subpackage ()
  (bazel-test--with-workspace dir nil
    (let ((file (expand-file-name "subdir/BUILD" dir)))
      (make-empty-file file :parents)
      (ert-with-test-buffer (:name file)
        (insert-file-contents file :visit)
        (ert-simulate-command '(bazel-find-repo-root))
        (should (derived-mode-p #'dired-mode))
        (should (file-equal-p default-directory dir))))))

(ert-deftest bazel-find-external-repo ()
  (bazel-test--with-workspace dir "find-external-repo.org"
    (ert-with-test-buffer (:name "MODULE.bazel")
      (bazel-test--visit dir "MODULE.bazel")
      (let ((bazel-command (list (expand-file-name "bazel.mock" dir))))
        (ert-info ("Main repository is not accepted")
          (should-error (bazel-find-external-repo "") :type 'user-error))
        (ert-info ("Unknown repository is not accepted")
          (should-error (bazel-find-external-repo "unknown") :type 'user-error))
        (ert-info ("Valid external repository runs Dired")
          (save-current-buffer
            (bazel-test--with-buffers
              (ert-simulate-command '(bazel-find-external-repo "ext"))
              (should (derived-mode-p #'dired-mode))
              (should
               (file-equal-p
                default-directory
                (expand-file-name "bazel-output-base/external/ext+" dir))))))
        (ert-info ("Verify completion")
          (let* ((collections ())
                 (completing-read-function
                  (lambda (_prompt collection &rest _args)
                    (push collection collections)
                    "unknown")))
            (should-error (call-interactively #'bazel-find-external-repo)
                          :type 'user-error)
            (should collections)
            (should-not (cdr collections))
            (should (equal (all-completions "" (car collections))
                           '("" "ext")))))))))

(ert-deftest bazel/refactor ()
  (bazel-test--with-workspace workspace "refactor.org"
    (pcase-dolist (`(,case ,want-actions)
                   '(("zero" 0)
                     ("one" 1)
                     ("two" 2)
                     ("not-formatted" 0)
                     ("error" 0)))
      (ert-info (case :prefix "Test case: ")
        (let ((dir (file-name-as-directory (expand-file-name case workspace))))
          (ert-with-test-buffer (:name "input.bzl")
            (bazel-test--visit dir "input.bzl")
            (bazel-starlark-mode)
            (should (equal (refactor-find-backends) '(bazel)))
            (let* ((eieio-backward-compatibility nil)
                   (bazel-buildifier-command bazel-test--buildifier)
                   (actions (refactor (point-min) (point-max))))
              (should (length= actions want-actions))
              (seq-do-indexed
               (lambda (action index)
                 (ert-info ((number-to-string index) :prefix "Action: ")
                   (should (refactor-action-p action))
                   (with-slots (title kind backend) action
                     (should (string-prefix-p "The \"/\" operator" title))
                     (should (string-suffix-p (if (eql want-actions 1) "."
                                                (format ". (%d)" (1+ index)))
                                              title))
                     (should (eq kind 'quickfix))
                     (should (eq backend 'bazel))
                     (refactor-backend-execute backend action))))
               actions))
            (should
             (equal
              (buffer-string)
              (with-temp-buffer
                (insert-file-contents (expand-file-name "output.bzl" dir))
                (buffer-string))))))))))

(ert-deftest bazel/refactor/buffer-modified ()
  (bazel-test--with-workspace dir "refactor.org"
    (ert-with-test-buffer (:name "input.bzl")
      (bazel-test--visit dir "one/input.bzl")
      (bazel-starlark-mode)
      (should (equal (refactor-find-backends) '(bazel)))
      (let* ((eieio-backward-compatibility nil)
             (bazel-buildifier-command bazel-test--buildifier)
             (actions (refactor (point-min) (point-max))))
        (insert "# foo\n")
        (should (length= actions 1))
        (let ((action (car actions))
              (tick (buffer-modified-tick)))
          (should (refactor-action-p action))
          (with-slots (kind backend) action
            (should (eq kind 'quickfix))
            (should (eq backend 'bazel))
            (refactor-backend-execute backend (car actions)))
          (should (eql (buffer-modified-tick) tick))))
      (goto-char (point-min))
      (should-not (search-forward "//" nil t)))))

(ert-deftest bazel/refactor/eldoc ()
  (bazel-test--with-workspace dir "refactor.org"
    (let ((bazel-buildifier-command bazel-test--buildifier))
      (ert-with-test-buffer (:name "input.bzl")
        (bazel-test--visit dir "one/input.bzl")
        (bazel-starlark-mode)
        ;; refactor.el won’t collect actions if the buffer isn’t displayed.
        (display-buffer (current-buffer))
        (let* ((docs-lists ())
               (refactor-indications '(eldoc-hint))
               (eldoc-documentation-strategy #'eldoc-documentation-compose)
               (eldoc-display-functions (list (lambda (docs _interactive)
                                                (push docs docs-lists)
                                                nil))))
          (refactor-suggestion-mode)
          (eldoc-mode)
          (eldoc :interactive)
          ;; Wait for asynchronous action collection.
          (bazel-test--wait-for "Buildifier finished"
            (not (bazel-test--buildifier-running-p)))
          (bazel-test--wait-for "Actions collected"
            docs-lists)
          (should (equal
                   docs-lists
                   '((("M-x refactor: The \"/\" operator for integer division is deprecated in favor of \"//\"."
                       :origin refactor-suggestion))))))))))

;;;; Test helpers

(put #'looking-at-p 'ert-explainer #'bazel-test--explain-looking-at-p)

(defun bazel-test--explain-looking-at-p (regexp)
  "ERT explainer for ‘looking-at-p’.
See Info node ‘(ert) Defining Explanation Functions’.  REGEXP is
the expected regular expression."
  (declare (ftype (function (string) t)))
  (cl-check-type regexp string)
  (unless (looking-at-p regexp)
    `(rest-of-line ,(buffer-substring-no-properties
                     (point) (line-end-position)))))

(defun bazel-test--set-up-workspace (workspace output-base)
  "Set up a fake workspace in WORKSPACE.
Create an empty MODULE.bazel file and an output base tree as described in
URL ‘https://bazel.build/remote/output-directories’.  The symbolic link
‘bazel-out’ in WORKSPACE will point to the output directory within
OUTPUT-BASE.  WORKSPACE and OUTPUT-BASE can be directory or file names."
  (declare (ftype (function (string string) null)))
  (cl-check-type workspace string)
  (cl-check-type output-base string)
  (make-empty-file (file-name-concat workspace "MODULE.bazel") :parents)
  (let ((out-dir (file-name-concat output-base "execroot" "_main" "bazel-out")))
    (make-directory out-dir :parents)
    (make-symbolic-link out-dir (file-name-as-directory workspace)))
  (make-directory (file-name-concat output-base "external"))
  nil)

(defun bazel-test--tangle (directory org-file)
  "Expand code blocks in ORG-FILE into DIRECTORY.
ORG-FILE is a filename within the “testdata” directory.  The code
blocks should have a ‘:tangle’ header argument specifying the
filename within DIRECTORY.
See Info node ‘(org) Extracting Source Code’."
  (declare (ftype (function (string string) null)))
  (cl-check-type directory string)
  (cl-check-type org-file string)
  ;; Tangling requires a file-visiting Org buffer in the destination directory.
  (let ((temp-file (expand-file-name "tangle.tmp.org" directory))
        (org-babel-tangle-body-hook
         (list (lambda ()
                 ;; Replace the %ROOTDIR% placeholder added by
                 ;; testdata/make_*_out by our temporary root.
                 (save-excursion
                   (let ((case-fold-search nil)
                         (search-spaces-regexp nil))
                     (goto-char (point-min))
                     (while (search-forward "%ROOTDIR%" nil t)
                       (replace-match
                        (file-name-unquote (directory-file-name directory))
                        :fixedcase :literal))))))))
    (copy-file
     (expand-file-name (concat "testdata/" org-file) bazel-test--directory)
     temp-file)
    (ert-with-test-buffer (:name org-file)
      ;; ‘file-name-unquote’ is required due to https://bugs.gnu.org/80718.
      ;; TODO: Remove file-name-unquote once we drop support
      ;; for Emacs 30 and 31.
      (bazel-test--visit directory (file-name-unquote temp-file))
      (org-mode)
      (org-babel-tangle))
    (delete-file temp-file))
  nil)

(defun bazel-test--visit (dir file)
  "Visit FILE in the current buffer.
FILE should be a file name relative to DIR.  The full name of the file
to visit is constructed as (expand-file-name FILE DIR)."
  (declare (ftype (function (string string) null)))
  (cl-check-type dir string)
  (cl-check-type file string)
  ;; We expand FILE ourselves and don’t use the return value of
  ;; ‘insert-file-contents’ since the latter loses quoting.
  (let ((absolute (expand-file-name file dir)))
    (insert-file-contents absolute :visit)
    ;; Simulate a few aspects of ‘find-file’.  Some functions require
    ;; ‘default-directory’ to be set as usual, and ‘find-buffer-visiting’ checks
    ;; the buffer’s true name and file number.
    (setq buffer-file-number (file-attribute-file-identifier
                              (file-attributes absolute))
          buffer-file-truename (abbreviate-file-name (file-truename absolute))
          default-directory (file-name-directory absolute)))
  nil)

(defun bazel-test--fake-registry (directory)
  "Install a fake index registry in a subdirectory of DIRECTORY.
Return a URL for the registry directory that can be used
with ‘git clone’."
  (declare (ftype (function (string) string)))
  (cl-check-type directory string)
  (let ((dir (file-name-as-directory (expand-file-name "bcr" directory))))
    (make-directory dir)
    (bazel-test--tangle dir "registry.org")
    (let ((vc-command-messages 'log)
          (default-directory dir))
      (vc-git-command nil 0 nil "init")
      (vc-git-command nil 0 nil "config" "set" "user.email" "test@test.test")
      (vc-git-command nil 0 nil "config" "set" "user.name" "Test")
      (vc-git-command nil 0 nil "add" ".")
      (vc-git-command nil 0 nil "commit" "--message=Initial commit"))
    (concat "file://" (file-name-unquote dir))))

(defun bazel-test--buildifier-running-p ()
  "Return whether we have a running Buildifier process.
This relies on the variable ‘bazel-buildifier-command’."
  (declare (ftype (function () t)))
  (cl-some (lambda (process)
             (and (eq (process-type process) 'real)
                  (file-equal-p (car (process-command process))
                                bazel-buildifier-command)))
           (process-list)))

;;; test.el ends here
