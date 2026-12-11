;;; bazel.el --- Bazel support for Emacs -*- lexical-binding: t; -*-

;; URL: https://github.com/bazel-contrib/bazel.el
;; Keywords: build tools, languages
;; Package-Requires: ((emacs "30.1"))
;; Version: 0.3.0

;; Copyright (C) 2018-2023, 2026 Google LLC
;; Licensed under the Apache License, Version 2.0 (the "License");
;; you may not use this file except in compliance with the License.
;; You may obtain a copy of the License at
;;
;;      http://www.apache.org/licenses/LICENSE-2.0
;;
;; Unless required by applicable law or agreed to in writing, software
;; distributed under the License is distributed on an "AS IS" BASIS,
;; WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
;; See the License for the specific language governing permissions and
;; limitations under the License.

;;; Commentary:

;; This package provides support for the Bazel build system.  See
;; https://bazel.build/ for background on Bazel.  See “manual.org” for usage
;; instructions.

;;; Code:

(require 'cl-lib)
(require 'compile)
(require 'easymenu)
(require 'ffap)
(require 'filenotify)
(require 'imenu)
(require 'json)
(require 'multisession)
(require 'project)
(require 'python)
(eval-when-compile (require 'subr-x))
(require 'testcover)
(require 'vc-git)
(require 'which-func)
(require 'xref)

;;;; Customization options

(defgroup bazel nil
  "Package for editing, building, and running code using Bazel."
  :group 'languages
  :link '(custom-manual "(bazel.el) Top")
  :link '(url-link "https://bazel.build")
  :link '(url-link "https://github.com/bazel-contrib/bazel.el"))

(defcustom bazel-command '("bazel")
  "Command and arguments that should be used to invoke Bazel.
The arguments are used as startup options; see URL
‘https://bazel.build/docs/user-manual#startup-options’.  To add
command options, use the option ‘bazel-command-options’ instead.
Instead of specifying startup options here, it’s typically
preferable to use a ‘.bazelrc’ file instead; see URL
‘https://bazel.build/run/bazelrc’."
  :type '(repeat string)
  :risky t
  :group 'bazel
  :link '(custom-manual "(bazel.el) Customization"))

(defcustom bazel-command-options nil
  "Command-line options for all Bazel commands.
The commands ‘bazel-build’, ‘bazel-test’ etc. insert these
options after the command (‘build’, ‘test’, etc.); see URL
‘https://bazel.build/docs/user-manual#build-options’.  To add
startup options, use the option ‘bazel-command’ instead.  Instead
of specifying startup options here, it’s typically preferable to
use a ‘.bazelrc’ file instead; see URL
‘https://bazel.build/run/bazelrc’.  Use this option only for
Bazel options that are really Emacs-specific, such as
‘--tool_tag=emacs’."
  :type '(repeat string)
  :risky t
  :group 'bazel
  :link '(custom-manual "(bazel.el) Customization"))

(defcustom bazel-buildifier-command "buildifier"
  "Command to run Buildifier."
  :type 'string
  :risky t
  :group 'bazel
  :link '(custom-manual "(bazel.el) Customization")
  :link '(url-link
          "https://github.com/bazel-contrib/buildtools/blob/main/buildifier/README.md"))

(defcustom bazel-buildozer-command '("buildozer")
  "Command and options to run Buildozer."
  :type '(repeat string)
  :risky t
  :group 'bazel
  :link '(custom-manual "(bazel.el) Running Bazel")
  :link '(url-link
          "https://github.com/bazel-contrib/buildtools/blob/main/buildozer/README.md"))

(defcustom bazel-buildifier-before-save nil
  "Specifies whether to run Buildifier in `before-save-hook'."
  :type 'boolean
  :risky t
  :group 'bazel
  :link '(custom-manual "(bazel.el) Buildifier")
  :link '(url-link
          "https://github.com/bazel-contrib/buildtools/blob/main/buildifier/README.md"))

(defun bazel--initialize-test-at-point-functions (option value)
  "Initialize the option ‘bazel-test-at-point-functions’.
See Info node ‘(elisp) Variable Definitions’ for an explanation
of the OPTION and VALUE arguments."
  (declare (ftype (function (symbol t) null)))
  (cl-check-type option symbol)
  (dolist (function (eval value t))
    (add-hook option function (if (eq function #'which-function) 80 10)))
  nil)

(defcustom bazel-test-at-point-functions
  '(bazel-c++-test-at-point bazel-go-test-at-point which-function)
  "Abnormal hook to find a test case at point.
Each function in this hook should check whether it recognizes the
area around point as a test case, and return a string that can be
used as value for Bazel’s --test_filter option if so.  The
default value of this option includes functions for some known
programming modes, as well as ‘which-function’ at low priority."
  :type 'hook
  :options '(bazel-c++-test-at-point bazel-go-test-at-point which-function)
  :initialize #'bazel--initialize-test-at-point-functions
  :risky t
  :group 'bazel
  :link '(custom-manual "(bazel.el) Extending")
  :link '(url-link "https://bazel.build/docs/user-manual#test-filter")
  :link '(url-link "https://bazel.build/reference/test-encyclopedia"))

(defcustom bazel-display-coverage nil
  "Specifies whether to parse compilation buffers for coverage information.
If nil, don’t attempt to find coverage information in compilation
buffers.  If t, always search for coverage information, and
display the coverage status in buffers that visit covered files.
If ‘local’, only do so for local files."
  :type '(radio (const :tag "Never" nil)
                (const :tag "Always" t)
                (const :tag "Only for local files" local))
  :group 'bazel
  :link '(custom-manual "(bazel.el) Running Bazel"))

(defface bazel-covered-line '((((background dark)) :background "#3D5C3A")
                              (t :background "#BEFFB8"))
  ;; Various shades of green.
  "Face for lines covered by unit tests."
  :group 'bazel
  :link '(custom-manual "(bazel.el) Running Bazel"))

(defface bazel-uncovered-line '((t :inherit testcover-nohits))
  "Face for lines not covered by unit tests."
  :group 'bazel
  :link '(custom-manual "(bazel.el) Running Bazel"))

(defcustom bazel-fix-visibility nil
  "Specifies whether to attempt to automatically add missing target visibility.
If nil, never attempt to fix target visibility.  If t, always
search compilation output for visibility errors and attempt to
fix them by calling Buildozer via ‘bazel-buildozer-command’.  If
‘ask’, prompt the user first for confirmation."
  :type '(radio (const :tag "Never" nil)
                (const :tag "Always" t)
                (const :tag "Ask" ask))
  :risky t
  :group 'bazel
  :link '(custom-manual "(bazel.el) Running Bazel"))

;;;; Commands to run Buildifier

(defvar-local bazel--buildifier-type nil
  "Type of the file that the current buffer visits.
This must be a symbol and a valid value for the Buildifier -type
flag.  See URL
‘https://github.com/bazel-contrib/buildtools/blob/v10.2.0/buildifier/config/validation.go#L29’.
If nil, don’t pass a -type flag to Buildifier.")

(defun bazel-buildifier (&optional type)
  "Format current buffer using Buildifier.
If TYPE is nil, detect the file type from the current major mode
and visited filename, if available.  Otherwise, TYPE must be one
of the symbols ‘build’, ‘bzl’, ‘workspace’, ‘module’, ‘repo’, ‘vendor’,
or ‘default’, corresponding to the file types documented at URL
‘https://github.com/bazel-contrib/buildtools/blob/main/buildifier/README.md#usage’."
  (declare (ftype (function (&optional (member build bzl workspace module
                                               repo vendor default))
                            null)))
  (interactive "*" bazel-mode)
  (cl-check-type type (member nil build bzl workspace module
                              repo vendor default))
  (let* ((dir default-directory)
         (input-file buffer-file-name)
         (temp-buffer (temp-buffer-window-setup "*buildifier*"))
         (type (or type bazel--buildifier-type))
         ;; Run Buildifier on a file to support remote BUILD files.
         (temp-file (make-nearby-temp-file "buildifier-input-"))
         (command `(,bazel-buildifier-command
                    ,@(bazel--buildifier-file-flags type input-file)
                    "--" ,(file-name-unquote (file-local-name temp-file)))))
    (write-region (point-min) (point-max) temp-file nil :silent)
    (with-current-buffer temp-buffer
      (compilation-insert-annotation "Running Buildifier in directory "
                                     (abbreviate-file-name dir) "\n\n"
                                     (combine-and-quote-strings command) ?\n))
    (let* ((default-directory dir)
           (inhibit-read-only t)
           (process-file-side-effects t)
           (return-code (apply #'process-file (car command) nil temp-buffer
                               nil (cdr command))))
      (if (eq return-code 0)
          (progn
            (insert-file-contents temp-file nil nil nil :replace)
            (delete-file temp-file)
            (kill-buffer temp-buffer))
        (with-current-buffer temp-buffer
          (when-let* ((root (bazel--repo-root (or input-file dir))))
            ;; Files in Buildifier error messages are local to the
            ;; repository root.  Make sure that ‘next-error’ finds them.
            (setq-local default-directory root))
          (goto-char (point-max))
          (compilation-insert-annotation
           ?\n "Process buildifier "
           (if (stringp return-code)
               (downcase return-code) ; signal name
             (format "exited abnormally with code %d" return-code))
           ?\n)
          (goto-char (point-min))
          (compilation-minor-mode))
        (temp-buffer-window-show temp-buffer))))
  nil)

(defun bazel--buildifier-before-save-hook ()
  "Run buildifer in `before-save-hook'."
  (declare (ftype (function () null)))
  (when bazel-buildifier-before-save
    (bazel-buildifier))
  nil)

;;;; ‘bazel-mode’ and child modes

(defconst bazel--magic-comment-regexp
  (rx (or "keep sorted"
          "do not sort"
          "@unused"
          "@unsorted-dict-items"
          "buildifier: leave-alone"
          (seq (or "buildifier" "buildozer") ": "
               "disable=" (+ (any "A-Za-z-")))))
  "Regular expression identifying magic comments known to Buildifier.

Many of these are documented at
URL ‘https://github.com/bazel-contrib/buildtools/blob/main/WARNINGS.md’.

The magic comments \"keep sorted\", \"do not sort\", and
\"buildifier: leave-alone\" don't look to be documented, but are
mentioned in the Buildifier source code at URL
`https://git.io/JOuVL' and have tests.")

(defconst bazel-font-lock-keywords-1
  `((,(rx line-start
          (or "include" "module" "repo" "visibility" "workspace")
          symbol-end)
     . 'font-lock-builtin-face)
    (,(rx line-start "load" symbol-end) . 'font-lock-keyword-face))
  "Value of ‘font-lock-keywords’ in ‘bazel-mode’ at font lock level 1.
Only includes file directives.
See Info node ‘(elisp) Levels of Font Lock’.")

(defconst bazel-font-lock-keywords-2
  `(,@bazel-font-lock-keywords-1
    ;; Keywords for BUILD files are the same as Starlark files.  Even if some of
    ;; them are forbidden in BUILD files, they should be highlighted.  See
    ;; https://github.com/bazelbuild/starlark/blob/master/spec.md.  “load” is
    ;; already included in level 1.
    (,(rx symbol-start
          (or "and" "break" "continue" "def" "elif" "else" "for" "if" "in"
              "lambda" "not" "or" "pass" "return")
          symbol-end)
     . 'font-lock-keyword-face)
    ;; Reserved keywords
    (,(rx symbol-start
          (or "as" "assert" "async" "await" "class" "del" "except" "finally"
              "from" "global" "import" "is" "nonlocal" "raise" "try" "while"
              "with" "yield")
          symbol-end)
     . 'font-lock-warning-face)
    ;; Highlight “fail”, like “signal” etc. in Lisp.
    (,(rx symbol-start (group "fail") (* blank) ?\() 1 font-lock-warning-face)
    ;; Constants
    (,(rx symbol-start (or "True" "False" "None") symbol-end)
     . 'font-lock-constant-face))
  "Value of ‘font-lock-keywords’ in ‘bazel-mode’ at font lock level 2.
Includes keywords and constants.
See Info node ‘(elisp) Levels of Font Lock’.")

(defconst bazel-font-lock-keywords-3
  `(,@bazel-font-lock-keywords-2
    ;; Some Starlark functions are exposed to BUILD files as builtins.  For
    ;; details see https://bazel.build/reference/be/functions.
    (,(rx line-start (or "package" "package_group" "exports_files") symbol-end)
     . 'font-lock-builtin-face)
    (,(rx symbol-start (group (or "glob" "select" "subpackages")) (* blank) ?\()
     1 font-lock-builtin-face)
    ;; Target names
    (bazel--find-target-name 2 'font-lock-variable-name-face prepend)
    ;; Magic comments
    (bazel--find-magic-comment 0 'font-lock-preprocessor-face prepend))
  "Value of ‘font-lock-keywords’ in ‘bazel-mode’ at font lock level 3.
Includes builtin functions.
See Info node ‘(elisp) Levels of Font Lock’.")

(defconst bazel-font-lock-keywords bazel-font-lock-keywords-1
  "Default value of ‘font-lock-keywords’ in ‘bazel-mode’.")

(defconst bazel-mode-syntax-table
  (let ((table (make-syntax-table)))
    ;; single line comment start
    (modify-syntax-entry ?# "<" table)
    ;; single line comment end
    (modify-syntax-entry ?\n ">" table)
    ;; strings using single quotes
    (modify-syntax-entry ?' "\"" table)
    ;; Some characters are word or symbol constituents in
    ;; ‘standard-syntax-table’, but should be punctuation characters in
    ;; ‘bazel-mode’.
    (modify-syntax-entry ?$ "." table)
    (modify-syntax-entry ?% "." table)
    (modify-syntax-entry ?& "." table)
    (modify-syntax-entry ?* "." table)
    (modify-syntax-entry ?+ "." table)
    (modify-syntax-entry ?- "." table)
    (modify-syntax-entry ?/ "." table)
    (modify-syntax-entry ?< "." table)
    (modify-syntax-entry ?= "." table)
    (modify-syntax-entry ?> "." table)
    (modify-syntax-entry ?| "." table)
    table)
  "Syntax table for `bazel-mode'.")

(defvar-keymap bazel-mode-map
  "C-c C-b" #'bazel-build
  "C-c C-t" #'bazel-test
  "C-c C-c" #'bazel-coverage
  "C-c C-r" #'bazel-run
  "C-c C-f" #'bazel-buildifier)

(define-derived-mode bazel-mode prog-mode "Bazel"
  "Major mode for editing Bazel files with Starlark-like syntax.
This is the parent mode for the more specific modes
‘bazel-build-mode’, ‘bazel-workspace-mode’, ‘bazel-module-mode’,
‘bazel-repo-mode’, ‘bazel-vendor-mode’, and ‘bazel-starlark-mode’."
  ;; Almost all Starlark code in existence uses 4 spaces for indentation.
  ;; Buildifier also enforces this style.
  (setq-local tab-width 4)
  (setq-local python-indent-offset 4)
  (setq-local python-indent-guess-indent-offset nil)
  (setq-local indent-tabs-mode nil)
  ;; Take over some syntactic constructs from ‘python-mode’.
  (setq-local comment-start "# ")
  (setq-local comment-start-skip (rx (+ ?#) (* (syntax whitespace))))
  (setq-local comment-end "")
  (setq-local comment-use-syntax t)
  (setq-local parse-sexp-ignore-comments t)
  (setq-local forward-sexp-function #'python-nav-forward-sexp)
  (setq-local font-lock-defaults '((bazel-font-lock-keywords
                                    bazel-font-lock-keywords-1
                                    bazel-font-lock-keywords-2
                                    bazel-font-lock-keywords-3)))
  (setq-local syntax-propertize-function python-syntax-propertize-function)
  (setq-local indent-line-function #'python-indent-line-function)
  (setq-local indent-region-function #'python-indent-region)
  (setq-local electric-indent-inhibit t)
  (setq-local prettify-symbols-alist python-prettify-symbols-alist)
  ;; Adapt some Python indentation style variables for Bazel.
  (setq-local python-indent-def-block-scale 1)
  ;; Treat magic comments as being separate paragraphs for filling.
  (setq-local paragraph-start
              (rx (or (seq (* (syntax whitespace)) (regexp comment-start-skip)
                           (regexp bazel--magic-comment-regexp))
                      (regexp paragraph-start))))
  (setq-local fill-paragraph-function #'python-fill-paragraph)
  (setq-local normal-auto-fill-function #'python-do-auto-fill)
  (add-hook 'before-save-hook #'bazel--buildifier-before-save-hook nil :local)
  (add-hook 'flymake-diagnostic-functions #'bazel-mode-flymake nil :local)
  (add-hook 'xref-backend-functions #'bazel-mode-xref-backend nil :local)
  (add-hook 'completion-at-point-functions #'bazel-completion-at-point
            nil :local)
  (when-let* ((filename buffer-file-name))
    ;; Initialize filename cache.
    (bazel--repo-relative-name filename))
  nil)

;;;###autoload
(define-derived-mode bazel-build-mode bazel-mode "BUILD.bazel"
  "Major mode for editing Bazel BUILD files."
  (setq bazel--buildifier-type 'build)
  ;; In BUILD files, we don’t have function definitions.  Instead, treat rule
  ;; target definitions (= Python statements) as functions.
  (setq-local beginning-of-defun-function #'python-nav-beginning-of-statement)
  (setq-local end-of-defun-function #'python-nav-end-of-statement)
  (add-hook 'which-func-functions #'bazel-current-target-name nil :local)
  (setq-local add-log-current-defun-function #'bazel-current-target-name)
  (setq-local imenu-create-index-function #'bazel-mode-create-index)
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/concepts/build-ref#packages
             (cons (rx ?/ (or "BUILD" "BUILD.bazel") eos) #'bazel-build-mode))

;;;###autoload
(define-derived-mode bazel-workspace-mode bazel-mode "WORKSPACE.bazel"
  "Major mode for editing Bazel WORKSPACE files."
  (setq bazel--buildifier-type 'workspace)
  ;; In WORKSPACE files, we don’t have function definitions.  Instead, treat
  ;; rule target definitions (= Python statements) as functions.
  (setq-local beginning-of-defun-function #'python-nav-beginning-of-statement)
  (setq-local end-of-defun-function #'python-nav-end-of-statement)
  (add-hook 'which-func-functions #'bazel-current-target-name nil :local)
  (setq-local add-log-current-defun-function #'bazel-current-target-name)
  (setq-local imenu-create-index-function #'bazel-mode-create-index)
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/concepts/build-ref#workspace
             ;; and
             ;; https://docs.google.com/document/d/1JtXIVnXyFZ4bmbiBCr5gsTH4-opZAFf5DMMb-54kES0/view#heading=h.y054fjub9max
             (cons (rx ?/ (or "WORKSPACE" "WORKSPACE.bazel" "WORKSPACE.bzlmod")
                       eos)
                   #'bazel-workspace-mode))

(defvar-keymap bazel-module-mode-map
  "C-c C-d" #'bazel-insert-dependency)

;;;###autoload
(define-derived-mode bazel-module-mode bazel-mode "MODULE.bazel"
  "Major mode for editing Bazel module files."
  (setq bazel--buildifier-type 'module)
  ;; In MODULE.bazel files, we don’t have function definitions.  Instead, treat
  ;; rule target definitions (= Python statements) as functions.
  (setq-local beginning-of-defun-function #'python-nav-beginning-of-statement)
  (setq-local end-of-defun-function #'python-nav-end-of-statement)
  (add-hook 'which-func-functions #'bazel-current-target-name nil :local)
  (setq-local add-log-current-defun-function #'bazel-current-target-name)
  (setq-local imenu-create-index-function #'bazel-mode-create-index)
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/build/bzlmod#module-bazel
             ;; and
             ;; https://bazel.build/rules/lib/globals/module#include
             (cons (rx ?/ (? (+ nonl) ?.) "MODULE.bazel" eos)
                   #'bazel-module-mode))

;;;###autoload
(define-derived-mode bazel-repo-mode bazel-mode "REPO.bazel"
  "Major mode for editing REPO.bazel files."
  (setq bazel--buildifier-type 'repo)
  ;; In REPO.bazel files, we don’t have function definitions.  Instead, treat
  ;; directives (= Python statements) as functions.
  (setq-local beginning-of-defun-function #'python-nav-beginning-of-statement)
  (setq-local end-of-defun-function #'python-nav-end-of-statement)
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://docs.google.com/document/d/1rS-B3d_sfZFY2AcSwIq2ibQc7X1lgeycddLJqjYKgOA/comment
             (cons (rx "/REPO.bazel" eos) #'bazel-repo-mode))

;;;###autoload
(define-derived-mode bazel-vendor-mode bazel-mode "VENDOR.bazel"
  "Major mode for editing VENDOR.bazel files."
  (setq bazel--buildifier-type 'vendor)
  ;; In VENDOR.bazel files, we don’t have function definitions.  Instead, treat
  ;; directives (= Python statements) as functions.
  (setq-local beginning-of-defun-function #'python-nav-beginning-of-statement)
  (setq-local end-of-defun-function #'python-nav-end-of-statement)
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/external/vendor#configure-vendor-mode
             (cons (rx "/VENDOR.bazel" eos) #'bazel-vendor-mode))

;;;###autoload
(define-derived-mode bazel-starlark-mode bazel-mode "Starlark"
  "Major mode for editing Bazel Starlark files."
  (setq bazel--buildifier-type 'bzl)
  ;; In Starlark files, we do have Python-like function definitions, so use the
  ;; Python commands to navigate.
  (setq-local beginning-of-defun-function #'python-nav-beginning-of-defun)
  (setq-local end-of-defun-function #'python-nav-end-of-defun)
  (add-hook 'which-func-functions #'python-info-current-defun nil :local)
  (setq-local add-log-current-defun-function #'python-info-current-defun)
  (setq-local imenu-extract-index-name-function
              #'bazel-mode-extract-function-name)
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/extending/concepts
             (cons (rx ?/ (+ nonl) ".bzl" eos) #'bazel-starlark-mode))

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/external/lockfile#lockfile-generation
             (cons (rx "/MODULE.bazel.lock" eos) #'js-json-mode))

(defvar bazel-module-history nil
  "Minibuffer history for Bazel module names.
This is used by ‘bazel-insert-dependency’.
See Info node ‘(emacs) Minibuffer History’,
and see Info node ‘(elisp) Minibuffer History’.")

(define-skeleton bazel-insert-dependency
  "Insert a “bazel_dep” statement at point.
See URL ‘https://bazel.build/rules/lib/globals/module#bazel_dep’ for a
description of “bazel_dep”.  Interactively, prompt for a module name
from the Bazel Central Registry; see URL
‘https://bazel.build/external/registry#bazel-central-registry’."
  ;; We store the BCR table in ‘v1’.  Note that ‘skeleton-insert’ evaluates the
  ;; interactor only when it’s first required (i.e., upon first encountering
  ;; ‘str’, unless passed to the skeleton function as argument), so we can
  ;; initialize ‘v1’ lexically after the interactor.  The ‘n’ element needs to
  ;; be the first to work correctly.
  (completing-read "Module: " v1 nil 'confirm nil 'bazel-module-history)
  n "bazel_dep(name = \"" '(setq v1 (bazel--central-registry)) str
  "\", version = \"" (gethash str v1) | _ "\")\n")

(function-put #'bazel-insert-dependency 'interactive-only t)
(function-put #'bazel-insert-dependency 'command-modes '(bazel-module-mode))

(cl-defstruct (bazel--central-registry
               (:constructor nil)
               (:constructor bazel--make-central-registry (last-update table))
               (:copier nil))
  "Cache for the contents of the Bazel Central Registry."
  (last-update nil
               :read-only t
               :type (or integer cons)
               :documentation "The timestamp of the last fetch")
  (table nil
         :read-only t
         :type hash-table
         :documentation "Map of module names to their most recent versions"))

(define-multisession-variable bazel--central-registry nil
  "Cache for the contents of the Bazel Central Registry.
If set, the value is a structure of type ‘bazel--central-registry’.")

(defun bazel--central-registry ()
  "Return the contents of the Bazel Central Registry.
Return a hashtable mapping package names to their most recent versions.
Use a cached value if the cache is not stale, and fetch the contents
from the registry otherwise."
  (declare (ftype (function () hash-table)))
  (let ((cache (multisession-value bazel--central-registry)))
    (if (and cache (time-less-p (time-subtract nil 3600)
                                (bazel--central-registry-last-update cache)))
        (bazel--central-registry-table cache)
      (let ((table (bazel--fetch-central-registry)))
        (setf (multisession-value bazel--central-registry)
              (bazel--make-central-registry (current-time) table))
        table))))

(defvar bazel--central-registry-url
  "https://github.com/bazelbuild/bazel-central-registry.git"
  "URL of the Bazel Central Registry Git repository.
This should only be overwritten in tests.")

(defun bazel--fetch-central-registry ()
  "Download the Bazel Central Registry.
Return a hashtable mapping package names to their most recent versions."
  (declare (ftype (function () hash-table)))
  ;; Cache the Git repository of the Bazel Central Registry locally.  We clone
  ;; into a new temporary directory each time.  Alternatively, we could keep a
  ;; single clone in a cache directory, but according to some benchmarks, that
  ;; would only be a bit faster (1.0 s vs. 1.3 s), and the added complexity
  ;; doesn’t seem worth it.  Be sure to bind ‘default-directory’ so that Git
  ;; runs on the correct host.
  (with-temp-buffer
    (let* ((git-dir
            (file-name-as-directory (make-temp-file "bcr-" :directory ".git")))
           (reporter
            (make-progress-reporter "Fetching Bazel Central Registry..." 0 4))
           (table (make-hash-table :test #'equal))
           (default-directory git-dir)
           (coding-system-for-read file-name-coding-system)
           (coding-system-for-write file-name-coding-system))
      ;; We only need the filenames in the registry, so we use a bare repisitory
      ;; and filter out blobs (--filter=blob:none).  We also don’t need history
      ;; (--depth=1) or tags (--no-tags).
      (vc-git-command nil 0 nil "clone" "--bare" "--single-branch"
                      "--filter=blob:none" "--depth=1" "--no-tags" "--"
                      bazel--central-registry-url ".")
      (progress-reporter-update reporter 1)
      ;; List the files in the modules directory.  The filenames are terminated
      ;; with NULL characters.  See
      ;; https://bazel.build/external/registry#index_registry for the directory
      ;; structure.  Instead of parsing the metadata.json files, we take the
      ;; module names and versions from the filenames.  We pass --git-dir so
      ;; this works even if the safe.bareRepository configuration option is set.
      (vc-git-command t 0 nil "--git-dir=." "ls-tree" "-r" "-z" "--name-only"
                      "--" "HEAD" "modules")
      (progress-reporter-update reporter 2)
      (goto-char (point-min))
      ;; Look for source.json files and take module names and versions from
      ;; their filenames.
      (while (not (eobp))
        (let* ((begin (point))
               (end (+ begin (skip-chars-forward "^\0"))))
          (pcase (buffer-substring-no-properties begin end)
            ;; See https://bazel.build/rules/lib/globals/module#module and
            ;; https://bazel.build/external/module#version-format for allowed
            ;; module names and version strings.  We use somewhat relaxed
            ;; formats here.
            ((rx bos "modules/"
                 (let mod (any "a-z") (* (any "a-z" "0-9" ?. ?- ?_))) ?/
                 (let ver (+ (any "A-Z" "a-z" "0-9" ?. ?+ ?-)))
                 "/source.json" eos)
             ;; If the version is newer than the one in the hashtable, update
             ;; the hashtable accordingly.  Note that we ignore errors when
             ;; parsing versions; module versions can contain arbitrary strings
             ;; that ‘version-to-list’ can’t parse.  Ignoring errors is harmless
             ;; since users can’t rely on the returned version to be correct
             ;; anyway.  The logic below simply takes the last version found in
             ;; the buffer if version parsing fails.
             (let ((max (gethash mod table)))
               (unless (and max (ignore-errors (version<= ver max)))
                 (puthash mod ver table))))))
        ;; Skip over NULL character.
        (forward-char))
      (progress-reporter-update reporter 3)
      ;; We delete the temporary directory only on success, so that the user can
      ;; investigate if something goes wrong.
      (delete-directory git-dir :recursive)
      (progress-reporter-done reporter)
      table)))

(defun bazel--clear-central-registry-cache ()
  "Clear the cache for the Bazel central registry."
  (declare (ftype (function () nil)))
  (setf (multisession-value bazel--central-registry) nil)
  (multisession-delete bazel--central-registry)
  nil)

(define-skeleton bazel-insert-http-archive
  "Insert an “http_archive” statement at point.
See URL ‘https://bazel.build/rules/lib/repo/http#http_archive’
for a description of “http_archive”.  Interactively, prompt for
an archive URL."
  "Archive download URL: "
  '(eval str t)                         ; force prompt now
  "http_archive(" \n
  "name = \"" _ "\"," \n
  "integrity = \"" _ "\"," \n
  "strip_prefix = \"" _ "\"," \n
  "urls = [" \n
  ?\" str "\"," \n
  "]," > \n
  ?\) >)

(function-put #'bazel-insert-http-archive 'interactive-only t)
(function-put #'bazel-insert-http-archive 'command-modes
              '(bazel-workspace-mode bazel-starlark-mode))
(make-obsolete #'bazel-insert-http-archive #'bazel-insert-dependency "v0.1.0")

;;;; ‘bazelrc-mode’

;;;###autoload
(define-derived-mode bazelrc-mode conf-space-mode "bazelrc"
  "Major mode for editing .bazelrc files."
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/run/bazelrc#bazelrc-file-locations
             (cons (rx ?/ (or "bazel.bazelrc" ".bazelrc") eos) #'bazelrc-mode))

(font-lock-add-keywords
 #'bazelrc-mode
 ;; https://bazel.build/run/bazelrc#imports
 (list (rx symbol-start (or "import" "try-import") symbol-end)))

;;;; ‘bazelignore-mode’

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://bazel.build/run/bazelrc#bazelignore
             (cons (rx "/.bazelignore" eos) #'bazelignore-mode))

;;;###autoload
(define-derived-mode bazelignore-mode prog-mode "bazelignore"
  "Major mode for editing .bazelignore files."
  (setq-local comment-start "# ")
  (setq-local comment-start-skip (rx bol (+ ?#) (* (syntax whitespace))))
  (setq-local comment-end "")
  (setq-local comment-use-syntax t)
  ;; In .bazelignore files, comments need to cover whole lines,
  ;; cf. https://github.com/bazelbuild/bazel/blob/9.2.0/src/main/java/com/google/devtools/build/lib/skyframe/IgnoredSubdirectoriesFunction.java#L208
  ;; We need to install a custom ‘syntax-propertize-function’ to deal with this.
  (setq-local syntax-propertize-function #'bazelignore--syntax-propertize)
  ;; Ensure that ‘syntax-propertize’ always looks at entire lines.
  (add-hook 'syntax-propertize-extend-region-functions
            #'syntax-propertize-wholelines nil :local)
  ;; .bazelignore files don’t have any keywords, but we still need to set
  ;; ‘font-lock-defaults’ to a non-nil value to enable syntactic fontification.
  ;; See Info node ‘(elisp) Font Lock Basics’.
  (setq-local font-lock-defaults '(nil))
  nil)

(defun bazelignore--syntax-propertize (start end)
  "Detect .bazelignore syntax between START and END.
‘bazelignore-mode’ uses this as ‘syntax-propertize-function’.
See Info node ‘(elisp) Syntax Properties’
and Info node ‘(elisp) Syntax Table Internals’."
  (declare (ftype (function (integer integer) null)))
  (save-excursion
    (goto-char start)
    (let ((case-fold-search nil)
          (search-spaces-regexp nil))
      (while (re-search-forward (rx bol ?#) end t)
        ;; 11 = comment start, 12 = comment end
        (put-text-property (match-beginning 0) (match-end 0)
                           'syntax-table '(11))
        (end-of-line)
        (unless (eobp)                  ; otherwise (1+ (point)) is invalid
          (put-text-property (point) (1+ (point))
                             'syntax-table '(12))))))
  nil)

;;;; ‘bazeliskrc-mode’

;;;###autoload
(define-derived-mode bazeliskrc-mode conf-unix-mode
  "Major mode for editing .bazeliskrc files."
  nil)

;;;###autoload
(add-to-list 'auto-mode-alist
             ;; https://github.com/bazelbuild/bazelisk#bazeliskrc-configuration-file
             (cons (rx "/.bazeliskrc" eos) #'bazeliskrc-mode))

;;;; Bazel Central Registry browser

;;;###autoload
(defun bazel-central-registry ()
  "Browse the Bazel Central Registry.
This displays a buffer that lists the modules in the Bazel Central
Registry together with their most recent version.  See URL
‘https://bazel.build/external/registry#bazel-central-registry’.

The buffer uses the major mode ‘bazel-central-registry-mode’.  In the
buffer, you can use the following keys:

\\{bazel-central-registry-mode-map}"
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let ((buffer (get-buffer-create "*Bazel Central Registry*")))
    (with-current-buffer buffer
      (bazel-central-registry-mode)
      (tabulated-list-print))
    (pop-to-buffer buffer))
  nil)

(defvar-keymap bazel-central-registry-mode-map
  "v" #'bazel-central-registry-visit-module)

(defun bazel-central-registry-visit-module ()
  "Visit the Bazel module at point in the default web browser."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive nil bazel-central-registry-mode)
  (let ((module (tabulated-list-get-id)))
    (unless module (user-error "No module at point"))
    (browse-url (concat "https://registry.bazel.build/modules/"
                        (url-hexify-string module))))
  nil)

(define-derived-mode bazel-central-registry-mode tabulated-list-mode "BCR"
  (setq-local tabulated-list-format [("Module" 50 t) ("Version" 30 nil)]
              tabulated-list-sort-key '("Module" . nil)
              tabulated-list-entries #'bazel--central-registry-entries)
  (tabulated-list-init-header)
  nil)

(defun bazel--central-registry-entries ()
  "Return entries for ‘bazel-central-registry-mode’.
This function (or its return value) can be used for the value
‘tabulated-list-entries’ in ‘bazel-central-registry-mode’."
  (declare (ftype (function () list)))
  (cl-loop for module being the hash-keys of (bazel--central-registry)
           using (hash-values version)
           collect `(,module [,module ,version])))

;;;; Menu item

(easy-menu-add-item
 menu-bar-tools-menu nil
 '("Bazel"
   ;; We enable the repository commands unconditionally because checking whether
   ;; we’re in a Bazel repository hits the filesystem and might be too slow.
   ["Build..." bazel-build]
   ["Compile current file" bazel-compile-current-file buffer-file-name]
   ["Test..." bazel-test]
   ["Test at point" bazel-test-at-point]
   ["Collect code coverage..." bazel-coverage]
   ["Run target..." bazel-run]
   ["Show definition of consuming rule target" bazel-show-consuming-target]
   ["Find BUILD file" bazel-find-build-file]
   ["Find WORKSPACE file" bazel-find-workspace-file]
   ["Find MODULE.bazel file" bazel-find-module-file]
   ["Find REPO.bazel file" bazel-find-repo-file]
   ["Find package directory" bazel-find-package-dir]
   ["Find repository root directory" bazel-find-repo-root]
   ["Find external repository directory" bazel-find-external-repo]
   ["Format buffer with Buildifier" bazel-buildifier
    (derived-mode-p 'bazel-mode)]
   ["Insert bazel_dep statement..." bazel-insert-dependency
    (derived-mode-p 'bazel-module-mode)]
   ["Browse the Bazel Central Registry..." bazel-central-registry])
 "Debugger (GDB)...")

;;;; Flymake support using Buildifier

(defvar-local bazel--flymake-process nil
  "Current Buildifier process for this buffer.
‘bazel-mode-flymake’ sets this variable to the most recent
Buildifier process for the current buffer.")

(defun bazel-mode-flymake (report-fn &rest _keys)
  "Flymake backend function for ‘bazel-mode’.
Use REPORT-FN to report linter warnings found by Buildifier.  See
URL
‘https://github.com/bazel-contrib/buildtools/blob/main/buildifier/README.md’
for how to install Buildifier.  The function ‘bazel-mode’ adds
this function to ‘flymake-diagnostic-functions’.  See Info node
‘(Flymake) Backend functions’ for details about Flymake
backends."
  (declare (ftype (function ((function (t &rest t) t) &rest t) null)))
  (cl-check-type report-fn function)
  (when-let* ((process bazel--flymake-process))
    ;; The order here is important: ‘delete-process’ will trigger the sentinel,
    ;; and then ‘bazel--flymake-process’ already has to be nil to avoid an
    ;; obsolete report.
    (setq bazel--flymake-process nil)
    (delete-process process))
  (let* ((non-essential t)
         (command `(,bazel-buildifier-command
                    ,@(bazel--buildifier-file-flags bazel--buildifier-type
                                                    buffer-file-name)
                    "-mode=check" "-format=json" "-lint=warn"))
         (input-buffer (current-buffer))
         (output-buffer (generate-new-buffer
                         (format " *Buildifier output for %s*" (buffer-name))))
         (error-buffer (generate-new-buffer
                        (format " *Buildifier errors for %s*" (buffer-name))))
         (sentinel
          (lambda (process event)
            (let ((success (string-equal event "finished\n")))
              ;; First, make sure that the buffer to be linted is still alive.
              (when (buffer-live-p input-buffer)
                (with-current-buffer input-buffer
                  ;; Don’t report anything if a new process has already been
                  ;; started.
                  (when (eq bazel--flymake-process process)
                    ;; Report even in case of failure so that Flymake doesn’t
                    ;; treat the backend as continuously running.
                    (funcall report-fn
                             (and success
                                  (bazel--make-diagnostics output-buffer)))
                    (setq bazel--flymake-process nil))))
              (if success
                  (progn (kill-buffer output-buffer)
                         (kill-buffer error-buffer))
                (flymake-log :warning
                             (concat "Buildifier process failed; "
                                     "see buffers ‘%s’ and ‘%s’ for details")
                             output-buffer error-buffer)))))
         ;; We always start a local process, even if visiting a remote
         ;; filename.  If Buildifier is installed locally, the reports should
         ;; match well enough.  Starting a remote process via Tramp tends to be
         ;; way too slow to run interactively.
         (process (make-process :name (format "Buildifier for %s" (buffer-name))
                                :buffer output-buffer
                                :command command
                                :coding '(utf-8-unix . utf-8-unix)
                                :connection-type 'pipe
                                :noquery t
                                :sentinel sentinel
                                :stderr error-buffer)))
    (setq bazel--flymake-process process)
    (without-restriction
      (process-send-region process (point-min) (point-max)))
    (process-send-eof process))
  nil)

(defun bazel--buildifier-file-flags (type filename)
  "Return a list of -path and -type flags for Buildifier.
TYPE should be one of the possible values of
‘bazel--buildifier-type’.  Use TYPE and FILENAME to derive
appropriate flags, if possible.  Otherwise, return an empty
list."
  (declare (ftype (function (symbol (or string null)) (or string null))))
  (cl-check-type type symbol)
  (cl-check-type filename (or string null))
  (append (when-let* (filename (name (bazel--repo-relative-name filename)))
            (list (concat "-path=" name)))
          (and type (list (concat "-type=" (symbol-name type))))))

(defun bazel--make-diagnostics (output-buffer)
  "Return Flymake diagnostics for the Buildifier report in OUTPUT-BUFFER.
OUTPUT-BUFFER should contain a JSON report for the file visited
by the current buffer as described in URL
‘https://github.com/bazel-contrib/buildtools/blob/main/buildifier/README.md#file-diagnostics-in-json’.
All filenames in OUTPUT-BUFFER are ignored; all messages are
attached to the current buffer.  Return a list of Flymake
diagnostics; see Info node ‘(Flymake) Backend functions’ for
details."
  (declare (ftype (function (buffer) list)))
  (cl-check-type output-buffer buffer)
  (cl-loop with report = (with-current-buffer output-buffer
                           (save-excursion
                             (without-restriction
                               (goto-char (point-min))
                               ;; Skip over standard error messages if possible.
                               (let ((case-fold-search nil)
                                     (search-spaces-regexp nil))
                                 (when (re-search-forward (rx bol ?{) nil t)
                                   (backward-char)
                                   (bazel--json-parse-buffer))))))
           for file across (gethash "files" report)
           nconc (cl-loop for warning across (gethash "warnings" file)
                          collect (bazel--diagnostic-for-warning warning))))

(defun bazel--diagnostic-for-warning (warning)
  "Return a Flymake diagnostic for the Buildifier WARNING.
WARNING should be a hashtable containing a single warning, as
described in URL
‘https://github.com/bazel-contrib/buildtools/blob/main/buildifier/README.md#file-diagnostics-in-json’."
  (declare (ftype (function (hash-table) t)))
  (cl-check-type warning hash-table)
  (let* ((case-fold-search nil)
         (search-spaces-regexp nil)
         (start (gethash "start" warning))
         (end (gethash "end" warning))
         ;; Note: Both line and column are one-based in the Buildifier output.
         (start-line (gethash "line" start))
         (start-column (1- (gethash "column" start)))
         (end-line (gethash "line" end))
         (end-column (1- (gethash "column" end)))
         (message (gethash "message" warning)))
    (when (and (= start-line end-line) (= start-column 0) (= end-column 1))
      ;; Heuristic: assume this means the entire line.  Buildifier emits this
      ;; e.g. for the module-docstring warning.  ‘bazel--line-column-pos’
      ;; ensures that we don’t cross line boundaries.
      (setq end-column (buffer-size)))
    (flymake-make-diagnostic
     (current-buffer)
     (bazel--line-column-pos start-line start-column)
     (bazel--line-column-pos end-line end-column)
     :warning
     (format-message "%s [%s] (%s)"
                     ;; We only take the first line of the message, otherwise
                     ;; it becomes too long and looks ugly.
                     (substring-no-properties message nil
                                              (string-match-p (rx ?\n) message))
                     (gethash "category" warning)
                     (gethash "url" warning)))))

;;;; Refactoring support using Buildifier

;; We don’t add a hard requirement on the ‘refactor’ library; it should only be
;; loaded when the user actually wants to perform a refactoring.  Note that
;; things like ‘add-hook’ or ‘cl-defmethod’ work just fine without the library
;; being loaded.

(add-hook 'refactor-backend-functions #'bazel-refactor-backend)

(defun bazel-refactor-backend ()
  "Backend for the ‘refactor’ library.
This gets added to the special hook ‘refactor-backend-functions’, which
see."
  (declare (ftype (function () symbol)))
  (and buffer-file-name
       (derived-mode-p #'bazel-mode)
       'bazel))

(cl-defmethod refactor-backend-name ((_backend (eql bazel)))
  "Return a human-readable-name for the Bazel refactoring backend."
  "Bazel")

(cl-defmethod refactor-backend-actions ((_backend (eql bazel)) _begin _end
                                        &key rkind callback _trigger-kind)
  "Compute refactorings for the Bazel backend.
See the documentation of the ‘refactor’ library for a description of the
arguments BACKEND, RKIND, and CALLBACK."
  (cl-check-type rkind symbol)
  (cl-check-type callback (or null function))
  (when-let* ((_ (or (null rkind) (eq rkind 'quickfix)))
              (file buffer-file-name))
    (let* ((input (current-buffer))
           (tick (buffer-chars-modified-tick input))
           (stdout (generate-new-buffer "*Buildifier output*" :nohook))
           (command
            `(,bazel-buildifier-command
              ,@(bazel--buildifier-file-flags bazel--buildifier-type file)
              "-mode=check" "-lint=warn" "-format=json")))
      (cl-flet ((parse ()
                  (prog1 (bazel--quickfix-actions file input stdout tick)
                    (kill-buffer stdout))))
        (if callback
            ;; Asynchronous mode, use ‘make-process’.
            ;;
            ;; We always start a local process, even if visiting a remote
            ;; filename.  If Buildifier is installed locally, the reports should
            ;; match well enough.  Starting a remote process via Tramp tends to
            ;; be way too slow to run as a background operation.
            ;;
            ;; We have to generate a throwaway buffer for the standard error to
            ;; avoid it being mixed with standard output.  Otherwise the
            ;; standard output could become unparseable.
            (let* ((stderr (generate-new-buffer "*Buildifier error*" :nohook))
                   (sentinel (lambda (_process event)
                               (funcall callback
                                        (when (string-equal event "finished\n")
                                          (parse)))
                               (kill-buffer stderr)
                               nil))
                   (process (make-process :name "Buildifier"
                                          :command command
                                          :connection-type 'pipe
                                          :buffer stdout
                                          :stderr stderr
                                          :coding 'utf-8-unix
                                          :sentinel sentinel
                                          :noquery t)))
              ;; Widen temporarily, otherwise the returned byte positions will
              ;; be bogus.
              (without-restriction
                (process-send-region process (point-min) (point-max)))
              (process-send-eof process)
              :async)
          ;; Synchronous mode, use ‘process-file’.
          ;;
          ;; We could use ‘call-process-region’ as an optimization for local
          ;; files, but that would make the code more complex, and
          ;; ‘call-process-region’ creates a temporary file for the input
          ;; anyway.
          (let ((stdin (make-nearby-temp-file "buildifier-input-"))
                (coding-system-for-write 'utf-8-unix)
                (coding-system-for-read 'utf-8-unix)
                (write-region-annotate-functions nil)
                (write-region-post-annotation-function nil)
                (format-alist nil)
                (process-file-side-effects nil))
            ;; Send the entire buffer contents (ignoring restrictions),
            ;; otherwise the returned byte positions will be bogus.
            (write-region nil nil stdin nil :silent)
            (let ((status (apply #'process-file (car command) stdin
                                 (list stdout nil) nil (cdr command))))
              (delete-file stdin)
              (if (eql status 0) (parse)
                (lwarn '(bazel refactor) :warning
                       "Buildifer command %S failed with status %S"
                       command status)
                nil))))))))

(cl-defmethod refactor-backend-execute ((_backend (eql bazel)) action)
  "Apply refactorings for the ‘bazel’ backend.
See the documentation of the ‘refactor’ library for a description of the
BACKEND and ACTION arguments."
  (require 'refactor)  ; load only when needed
  (when-let* ((changeset (bazel--refactor-changeset (oref action data))))
    (refactor-apply-changeset changeset))
  nil)

(cl-defstruct (bazel--refactor-data
               (:constructor nil)
               (:constructor bazel--make-refactor-data)
               (:copier nil))
  "Contains parsed Buildifier output for a single file.
This is used by ‘refactor-backend-execute’ to construct a changeset.  It
defines a single file edit operation.  The refactoring should replace
the bytes [BEGIN-BYTE, END-BYTE) with NEW-TEXT."
  (buffer nil :read-only t :type buffer
          :documentation "Buffer visiting the source file")
  (tick nil :read-only t :type integer
        :documentation
        "Value of ‘buffer-chars-modified-tick’ when this object was created")
  (file nil :read-only t :type string
        :documentation "Absolute file name")
  (begin-byte nil :read-only t :type integer
              :documentation "Zero-based start byte offset into the file")
  (end-byte nil :read-only t :type integer
            :documentation "Zero-based end byte offset into the file")
  (new-text nil :read-only t :type string
            :documentation "Text to replace the interval with"))

(defun bazel--quickfix-actions (file-name input output tick)
  "Return a list of refactoring actions of the kind ‘quickfix’.
FILE-NAME is the name of the file to which the actions apply, and INPUT
is a buffer visiting FILE-NAME.  OUTPUT should be a live buffer
containing Buildifier JSON output.  TICK is the return value of
\(buffer-chars-modified-tick INPUT) before computing the fixes; this is
used to prevent stale edits.  Return a (possibly empty) list of
‘refactor-action’ objects; their ‘data’ will be of type
‘bazel--refactor-data’."
  (declare (ftype (function (string buffer buffer integer) list)))
  (cl-check-type file-name string)
  (cl-check-type input buffer)
  (cl-check-type output buffer)
  (cl-check-type tick integer)
  (let ((json (with-current-buffer output
                (save-excursion
                  (goto-char (point-min))
                  (bazel--json-parse-buffer))))
        (actions ()))
    (pcase json
      ((map ("success" :false)
            ("files" `[,(map ("formatted" 't) ("valid" 't)
                             ("warnings" warnings))]))
       (seq-doseq (warning warnings)
         (pcase warning
           ((map ("actionable" 't) ("autoFixable" 't) ("message" message)
                 ("replacement" (map ("startByte" begin-byte)
                                     ("endByte" end-byte)
                                     ("newText" new-text))))
            (require 'refactor) ; load only when needed
            (push (refactor-action :title message
                                   :kind 'quickfix
                                   :preferred nil
                                   :backend 'bazel
                                   :data (bazel--make-refactor-data
                                          :buffer input
                                          :tick tick
                                          :file file-name
                                          :begin-byte begin-byte
                                          :end-byte end-byte
                                          :new-text new-text))
                  actions))))))
    (cl-callf nreverse actions)
    ;; ‘refactor’ deduplicates actions based on their title, but we do want
    ;; to allow multiple warnings with the same title.  So we append a
    ;; number to make the messages unique if necessary.
    (eieio-declare-slots title)
    (when (cdr actions)
      (dolist (group (seq-group-by (lambda (a) (oref a title)) actions))
        (let ((actions (cdr group)))
          (when (cdr actions)
            (cl-loop for a in actions and i from 1
                     do (cl-callf concat (oref a title) (format " (%d)" i)))))))
    actions))

(defun bazel--refactor-changeset (data)
  "Return a refactor changeset for DATA.
DATA should be a ‘bazel--refactor-data’ object.  If the original buffer
hasn’t been modified in the meantime, return a non-empty changeset,
i.e., a list of ‘refactor-operation’ objects."
  (declare (ftype (function (bazel--refactor-data) list)))
  (cl-check-type data bazel--refactor-data)
  (let ((buffer (bazel--refactor-data-buffer data))
        (tick (bazel--refactor-data-tick data))
        (file (bazel--refactor-data-file data))
        (begin-byte (bazel--refactor-data-begin-byte data))
        (end-byte (bazel--refactor-data-end-byte data))
        (new-text (bazel--refactor-data-new-text data)))
    (and (buffer-live-p buffer)
         (eql tick (buffer-chars-modified-tick buffer))
         (equal file (buffer-file-name buffer))
         (with-current-buffer buffer
           ;; We always send the buffer texts using the ‘utf-8-unix’ coding
           ;; system, so we have to use it here as well.
           (when-let* ((begin (filepos-to-bufferpos begin-byte nil 'utf-8-unix))
                       (end (filepos-to-bufferpos end-byte nil 'utf-8-unix)))
             (list (refactor-file-edit :file file
                                       :edits `((,begin ,end ,new-text)))))))))

(declare-function refactor-action "refactor" (&rest slots))
(declare-function refactor-file-edit "refactor" (&rest slots))
(declare-function refactor-apply-changeset "refactor" (operations &rest keys))

;;;; XRef backend

;; This backend is optimized for speed, not correctness.  This means that we
;; use heuristics to find BUILD files and targets.  In particular, we assume
;; that if a target looks like it refers to a file and the file exists, it
;; actually refers to that file.

(defun bazel-mode-xref-backend ()
  "XRef backend function for ‘bazel-mode’.
This gets added to ‘xref-backend-functions’."
  (declare (ftype (function () (member bazel-mode nil))))
  (and (derived-mode-p 'bazel-mode)
       buffer-file-name
       ;; It only makes sense to find targets if we are in a repository,
       ;; otherwise we don’t know how to resolve absolute labels.
       (bazel--repo-root buffer-file-name)
       'bazel-mode))

(cl-defstruct (bazel--label
               (:constructor nil)
               (:constructor bazel--make-label (repository package target))
               (:copier nil))
  "Represents a Bazel label, broken down into repository, package, and target."
  (repository nil :read-only t :type (or string null)
              :documentation "The apparent name of an external repository,
or nil for the current repository.")
  (package nil :read-only t :type (or string null)
           :documentation "The package name, or nil for the current package.")
  (target nil :read-only t :type string
          :documentation "The local target name within its package."))

(cl-defmethod xref-backend-identifier-at-point ((_backend (eql bazel-mode)))
  "Return the Bazel label at point as an XRef identifier."
  ;; This only detects string literals representing labels.
  (when-let* ((identifier (bazel--string-at-point))
              (label (bazel--parse-label identifier)))
    (let* ((file buffer-file-name)
           (root (and file (bazel--repo-root file))))
      (unless (bazel--label-package label)
        ;; Save the current package if possible by canonicalizing the label.
        (when-let* (file root (dir (bazel--package-dir file root)))
          (setq label (bazel--make-label (bazel--label-repository label)
                                         (bazel--package-name dir root)
                                         (bazel--label-target label)))))
      (bazel--make-xref-identifier root label))))

(cl-defmethod xref-backend-definitions ((_backend (eql bazel-mode)) identifier)
  "Return locations where the Bazel target IDENTIFIER might be defined.
IDENTIFIER should be an XRef identifier returned by
‘xref-backend-identifier-at-point’ with the same backend."
  (cl-check-type identifier string)
  ;; Reparse the identifier so that users can invoke ‘xref-find-definitions’
  ;; and enter a label directly.
  (let ((file buffer-file-name))
    (when-let* ((label (bazel--parse-label identifier))
                (root (or (get-text-property 0 'bazel-mode-workspace identifier)
                          (and file (bazel--repo-root file)))))
      ;; Try to make the label absolute.
      (unless (bazel--label-package label)
        (when-let* (file
                    (dir (bazel--package-dir file root))
                    (package (bazel--package-name dir root)))
          (setq label (bazel--make-label (bazel--label-repository label)
                                         package
                                         (bazel--label-target label)))))
      ;; Only continue if we have a package name now, otherwise there’s no way
      ;; to locate the definition.
      (when-let* ((_ (bazel--label-package label))
                  (location (bazel--target-location root label)))
        (list (xref-make (bazel--canonical label) location))))))

(cl-defmethod xref-backend-identifier-completion-table
  ((_backend (eql bazel-mode)))
  "Return a completion table for Bazel targets."
  (bazel--target-completion-table nil nil))

(defun bazel--make-xref-identifier (repo-root label)
  "Return a string that can be used as an XRef identifier for a Bazel target.
REPO-ROOT should be the name or file name of the root directory of a
Bazel repository or nil if not known, and LABEL should be a
‘bazel--label’ object describing an absolute Bazel label."
  (declare (ftype (function ((or string null) bazel--label) string)))
  (cl-check-type repo-root (or string null))
  (cl-check-type label bazel--label)
  (when repo-root
    (setq repo-root (file-name-as-directory (expand-file-name repo-root))))
  ;; Save the current repository directory as text property in case the user
  ;; switches directories between this call and selecting a reference.
  ;; ‘xref-backend-definitions’ falls back to the current repository if the
  ;; property isn’t present so that users can still invoke
  ;; ‘xref-find-definitions’ and enter a label manually.
  (propertize (bazel--canonical label)
              ;; The text property should really be called ‘bazel-repository’,
              ;; but we stick to the old name since it’s technically public.
              'bazel-mode-workspace repo-root))

;;;; Jumping from a source file to its consuming target

;;;###autoload
(defun bazel-show-consuming-target ()
  "Find the definition of the rule target consuming the current file.
The current buffer must visit a file, and the file must be in a
Bazel repository.  Use ‘xref-show-definitions-function’ to display
the rule target definition.  Right now, perform a best-effort attempt
for finding the consuming rule target by a textual search in the BUILD
file."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((source-file (or buffer-file-name
                          (user-error "Buffer doesn’t visit a file")))
         (root (or (bazel--repo-root source-file)
                   (user-error "File is not in a Bazel repository")))
         (dir (or (bazel--package-dir source-file root)
                  (user-error "File is not in a Bazel package")))
         (package (or (bazel--package-name dir root)
                      (user-error "File is not in a Bazel package")))
         (build-file (or (bazel--locate-build-file dir)
                         (user-error "No BUILD file found")))
         (relative-file (file-relative-name source-file dir))
         (case-fold-file (file-name-case-insensitive-p source-file))
         (target (or (bazel--consuming-target build-file relative-file
                                              case-fold-file nil)
                     (user-error "No rule target for file %s found"
                                 relative-file)))
         ;; We press ‘xref-find-definitions’ into service for finding and
         ;; showing the rule target definition.  For that to work, our Xref
         ;; backend must be found unconditionally.
         (xref-backend-functions (list (lambda () 'bazel-mode))))
    (xref-find-definitions
     ;; Create a target identifier similar to what
     ;; ‘xref-backend-identifier-at-point’ returns.
     (bazel--make-xref-identifier root (bazel--make-label nil package target))))
  nil)

(define-obsolete-function-alias 'bazel-show-consuming-rule
  #'bazel-show-consuming-target "2026-04-16")

(defun bazel--consuming-target
    (build-file source-file case-fold-file only-tests)
  "Return the name of the rule target in BUILD-FILE that consumes SOURCE-FILE.
If CASE-FOLD-FILE is non-nil, ignore filename case when
searching.  If ONLY-TESTS is non-nil, look only for test targets.
Return nil if no consuming rule target was found."
  (declare (ftype (function (string string t t) (or string null))))
  (cl-check-type build-file string)
  (cl-check-type source-file string)
  ;; Prefer a buffer that’s already visiting BUILD-FILE.
  (bazel--call-with-file-buffer build-file
    (lambda (existing)
      (unless existing (bazel-build-mode))  ; for correct syntax tables
      (let ((case-fold-search nil)
            (search-spaces-regexp nil))
        (save-excursion
          ;; Don’t widen; if the rule target definition isn’t found within the
          ;; accessible portion of the current buffer, that’s probably what the
          ;; user wants.
          (goto-char (point-min))
          ;; We perform a simple textual search for rule target definitions with
          ;; “srcs” attributes that contain references to SOURCE-FILE.  That’s
          ;; in no way exact, but faster than invoking “bazel query”, and most
          ;; BUILD files are regular enough for this approach to give acceptable
          ;; results.
          (cl-block nil
            (while (let ((case-fold-search case-fold-file))
                     (re-search-forward (rx (group (any "\"'"))
                                            (? ?:) (literal source-file)
                                            (backref 1))
                                        nil t))
              (let ((begin (match-beginning 0))
                    (end (match-end 0)))
                (goto-char begin)
                (python-nav-up-list -1)     ; move to start of attribute value
                (when (looking-back
                       (rx symbol-start "srcs" (* blank) ?= (* blank))
                       (line-beginning-position))
                  (when-let* ((target-name (bazel-current-target-name)))
                    (when (or (not only-tests) (bazel--in-test-target-p))
                      (cl-return target-name))))
                ;; Ensure we don’t loop forever if we ended up in a weird place.
                (goto-char end)))))))))

(defun bazel--target-location (repo-root label)
  "Return an ‘xref-location’ for a Bazel target.
REPO-ROOT is be the name or file name of a Bazel repository root
directory, and LABEL is a ‘bazel--label’ object that should describe an
absolute Bazel label.  If LABEL refers to an external repository, the
name is treated as an apparent repository name as seen from the
repository in REPO-ROOT.  If no target was found, return nil.  This
function uses heuristics to find the target; in particular, it assumes
that a target that looks like a valid file target is indeed a file
target."
  (declare (ftype (function (string bazel--label) (or xref-location null))))
  (cl-check-type repo-root string)
  (cl-check-type label bazel--label)
  (let ((repo (bazel--label-repository label))
        (package (bazel--label-package label))
        (target (bazel--label-target label)))
    (cl-check-type package string)
    (cl-check-type target string)
    (when-let* ((root (bazel--external-repo-root repo repo-root)))
      (let* ((dir (expand-file-name package root))
             (filename (expand-file-name target dir)))
        (if (file-exists-p filename)
            ;; A label that likely refers to a source file.
            (bazel--file-location filename)
          ;; A label that likely refers to a rule target.  Try to find the
          ;; target definition in the BUILD file of the package.
          (when-let* ((build-file (bazel--locate-build-file dir)))
            (bazel--rule-target-location build-file target)))))))

;;;; Completion support

(defun bazel-completion-at-point ()
  "Provide completion of Bazel target labels at point.
‘bazel-mode’ adds this function to
‘completion-at-point-functions’.
See Info node ‘(elisp) Completion in Buffers’ for context."
  (declare (ftype (function () list)))
  ;; This function should be fast, so we perform the quick checks (reading
  ;; variables, syntax tables) first before hitting the filesystem to find the
  ;; repository root.
  (when-let* ((file-name buffer-file-name)
              (_ (derived-mode-p 'bazel-mode)))
    ;; We assume for now that labels always appear as strings.  That should
    ;; cover most cases (e.g. “deps” attributes), but not add large amounts of
    ;; false positives.
    (let ((state (syntax-ppss)))
      (when (ppss-string-terminator state) ; in string
        (let ((start (1+ (ppss-comment-or-string-start state))))
          (save-excursion
            ;; Jump to the closing quotation mark.
            (parse-partial-sexp (point) (point-max) nil nil state
                                'syntax-table)
            (let ((end (1- (point))))
              (when-let* ((_ (>= end start))
                          (table (bazel--completion-at-point-table start)))
                (list start end table)))))))))

(defun bazel--completion-at-point-table (start)
  "Return a completion table for ‘completion-at-point-functions’.
This is a helper function for ‘bazel-completion-at-point’.
Provide completions for the Bazel file that the current buffer
visits.  START should be the buffer position of the beginning of
the target name to complete.  If ‘non-essential’ is non-nil and
the buffer visits a remote file, avoid hitting the filesystem and
only complete rule targets defined within the current buffer."
  (declare (ftype (function (integer) t)))
  (cl-check-type start natnum)
  (bazel--target-completion-table-with-metadata
   (if (and non-essential (file-remote-p default-directory))
       ;; Completing targets in other packages would require filesystem
       ;; access.  Only complete local rule targets starting with a colon.
       (when (eql (char-after start) ?:)
         (bazel--completion-table-with-prefix ":"
           (completion-table-with-cache
            (lambda (prefix)
              (cl-check-type prefix string)
              (bazel--complete-targets prefix nil))
            completion-ignore-case)))
     (bazel--target-completion-table nil nil))))

(defun bazel--file-location (filename)
  "Return an ‘xref-location’ for the source file FILENAME."
  (declare (ftype (function (string) xref-location)))
  (cl-check-type filename string)
  ;; The location actually refers to the whole file.  Avoid jumping around
  ;; within the already-visited file by pretending the reference isn’t found so
  ;; that we return point.
  (bazel--xref-location filename (lambda ())))

(defun bazel--complete-files (directory prefix)
  "Return file names in DIRECTORY starting with PREFIX.
Exclude files that are normally not Bazel targets, such as
directories and BUILD files.

The returned file names have a ‘bazel-target-kind’ property of
\"source file\"."
  (declare (ftype (function (string string) list)))
  (cl-check-type directory string)
  (cl-check-type prefix string)
  (let ((files ()))
    (dolist (filename (file-name-all-completions prefix directory))
      (and (not (directory-name-p filename))
           (not (member filename '("BUILD" "BUILD.bazel"
                                   "WORKSPACE" "WORKSPACE.bazel"
                                   "MODULE.bazel" "REPO.bazel" "VENDOR.bazel")))
           (not (equal (file-name-extension filename) "BUILD"))
           (not (string-prefix-p "bazel-" filename))
           (push (propertize filename 'bazel-target-kind "source file") files)))
    (sort files #'string-lessp)))

(defun bazel--rule-target-location (build-file name)
  "Return an ‘xref-location’ for a rule target definition within a BUILD file.
The name of the BUILD file is BUILD-FILE, and NAME is the local
name of the rule target.  If a definition for NAME doesn’t seem to exist
in BUILD-FILE, return a location referring to an arbitrary position
within the BUILD file."
  (declare (ftype (function (string string) xref-location)))
  (cl-check-type build-file string)
  (cl-check-type name string)
  (bazel--xref-location build-file (lambda () (bazel--find-rule-target name))))

(defun bazel--find-rule-target (name)
  "Find the rule target definition with the given NAME in the current buffer.
The current buffer should visit a BUILD file.  If there’s a definition
of a rule target with the given NAME, return its location.  Otherwise,
return nil."
  (declare (ftype (function (string) (or integer null))))
  (cl-check-type name string)
  (let ((case-fold-search nil)
        (search-spaces-regexp nil))
    (save-excursion
      (without-restriction
        (goto-char (point-min))
        ;; Heuristic: we search for a “name” attribute as it would show up
        ;; in typical BUILD files.  That’s not 100% correct, but doesn’t
        ;; rely on external processes and should work fine in common cases.
        (cl-block nil
          (while (re-search-forward
                  (rx symbol-start "name" (* blank) ?= (* blank)
                      (group (any "\"'")) (group (literal name)) (backref 1))
                  nil t)
            (let ((position (match-beginning 2)))
              (unless (python-syntax-comment-or-string-p)
                (cl-return position)))))))))

(defun bazel--xref-location (filename find-function)
  "Return an ‘xref-location’ for some entity within FILENAME.
FIND-FUNCTION should be a function taking zero arguments.  This
function calls FIND-FUNCTION in some buffer containing the
contents of FILENAME.  FIND-FUNCTION should then either return
nil (if the entity isn’t found) or the position of the entity
within the current buffer.  FIND-FUNCTION should not move point
or change the buffer state permanently."
  (declare (ftype (function (string (function () (or null integer)))
                            xref-location)))
  (cl-check-type filename string)
  (cl-check-type find-function function)
  ;; Prefer a buffer that already visits FILENAME.
  (bazel--call-with-file-buffer filename
    (lambda (existing)
      (let ((found (funcall find-function)))
        (if existing
            ;; If not found, use point to avoid jumping around in the buffer.
            (xref-make-buffer-location (current-buffer) (or found (point)))
          (goto-char (or found (point-min)))
          (xref-make-file-location filename
                                   (line-number-at-pos)
                                   (- (point) (line-beginning-position))))))))

(defun bazel--complete-targets (prefix only-tests)
  "Find all rule targets starting with the given PREFIX in the current buffer.
The current buffer should visit a BUILD file.  Return a list of
target names that start with PREFIX.  If ONLY-TESTS is non-nil,
restrict the returned targets to test targets.

The returned target name strings have a ‘bazel-target-kind’ property
that specifies the rule kind if the target, if it can be determined."
  (declare (ftype (function (string t) list)))
  (cl-check-type prefix string)
  (when (derived-mode-p 'bazel-mode)
    (let ((case-fold-search nil)
          (search-spaces-regexp nil)
          (targets ()))
      (save-excursion
        ;; We don’t widen here.  If the user has narrowed the buffer, it’s fair
        ;; to assume they only want completions within the narrowed portion.
        (goto-char (point-min))
        (while (re-search-forward
                (rx symbol-start "name" (* blank) ?= (* blank)
                    (group (any "\"'"))
                    (group (literal prefix) (* (not (any "\"'\n"))))
                    (backref 1))
                nil t)
          (let ((name (match-string-no-properties 2)))
            (unless (python-syntax-comment-or-string-p)
              (let ((kind (bazel--target-kind)))
                (when (or (not only-tests) (bazel--is-test-target-p kind))
                  (push (if kind (propertize name 'bazel-target-kind kind) name)
                        targets)))))))
      (nreverse targets))))

(defun bazel--target-kind ()
  "Return the rule kind of the rule target at point.
This is a heuristic.  Return nil if the rule kind can’t be determined."
  (declare (ftype (function () (or null string))))
  (save-excursion
    (let ((case-fold-search nil)
          (search-spaces-regexp nil))
      (python-nav-beginning-of-statement)
      (when (looking-at (rx symbol-start
                            (group (+ (or (syntax word) (syntax symbol))))
                            (* blank) ?\())
        (match-string-no-properties 1)))))

(defun bazel--is-test-target-p (kind)
  "Return non-nil if KIND is a test rule kind."
  (declare (ftype (function ((or null string)) t))
           (side-effect-free t))
  (cl-check-type kind (or null string))
  ;; A rule target is a test target if and only if its rule name ends in
  ;; “_test”.  See
  ;; https://bazel.build/extending/rules#executable_rules_and_test_rules.
  (and kind (string-suffix-p "_test" kind)))

(defun bazel--in-test-target-p ()
  "Return non-nil if point is probably in a test rule target definition."
  (declare (ftype (function () t)))
  (bazel--is-test-target-p (bazel--target-kind)))

;;;; Finding BUILD files and repository boundary files

;;;###autoload
(defun bazel-find-build-file ()
  "Find the BUILD file for the current package."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((source-file
          (or buffer-file-name default-directory
              (user-error "Buffer doesn’t visit a file or directory")))
         (root (or (bazel--repo-root source-file)
                   (user-error "File is not in a Bazel repository")))
         (dir (or (bazel--package-dir source-file root)
                  (file-name-directory source-file)))
         (build-file (or (bazel--locate-build-file dir)
                         (expand-file-name "BUILD.bazel" dir))))
    (find-file build-file))
  nil)

;;;###autoload
(defun bazel-find-workspace-file ()
  "Find the WORKSPACE file for the current Bazel repository."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((source-file
          (or buffer-file-name default-directory
              (user-error "Buffer doesn’t visit a file or directory")))
         (root (or (bazel--repo-root source-file)
                   (user-error "File is not in a Bazel repository")))
         (workspace-file (or (bazel--locate-workspace-file root)
                             (expand-file-name "WORKSPACE.bazel" root))))
    (find-file workspace-file))
  nil)

;;;###autoload
(defun bazel-find-module-file ()
  "Find the MODULE.bazel file for the current Bazel workspace."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((source-file
          (or buffer-file-name default-directory
              (user-error "Buffer doesn’t visit a file or directory")))
         (root (or (bazel--repo-root source-file)
                   (user-error "File is not in a Bazel workspace")))
         (module-file (expand-file-name "MODULE.bazel" root)))
    (find-file module-file))
  nil)

;;;###autoload
(defun bazel-find-repo-file ()
  "Find the REPO.bazel file for the current Bazel workspace."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((source-file
          (or buffer-file-name default-directory
              (user-error "Buffer doesn’t visit a file or directory")))
         (root (or (bazel--repo-root source-file)
                   (user-error "File is not in a Bazel workspace")))
         (repo-file (expand-file-name "REPO.bazel" root)))
    (find-file repo-file))
  nil)

;;;; Finding special directories

;;;###autoload
(defun bazel-find-package-dir ()
  "Find the current Bazel package directory in a Dired buffer."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((file (or buffer-file-name default-directory
                   (user-error "Buffer doesn’t visit a file or directory")))
         (root (or (bazel--repo-root file)
                   (user-error "File is not in a Bazel repository")))
         (dir (or (bazel--package-dir file root)
                  (user-error "File is not in a Bazel package"))))
    (dired dir))
  nil)

;;;###autoload
(defun bazel-find-repo-root ()
  "Find the current repository’s root directory in a Dired buffer."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((file (or buffer-file-name default-directory
                   (user-error "Buffer doesn’t visit a file or directory")))
         (root (or (bazel--repo-root file)
                   (user-error "File is not in a Bazel repository"))))
    (dired root))
  nil)

;;;###autoload
(defun bazel-find-external-repo (apparent-name)
  "Find the root directory of the external repository with the APPARENT-NAME.
Interactively, prompt for the apparent repository name."
  (declare (ftype (function (string) null))
           (interactive-only t))
  (interactive (list (bazel--read-apparent-repo-name)))
  (cl-check-type apparent-name string)
  (when (string-empty-p apparent-name)
    (user-error "Please enter an apparent repository name"))
  (let* ((file (or buffer-file-name default-directory
                   (user-error "Buffer doesn’t visit a file or directory")))
         (root (or (bazel--repo-root file)
                   (user-error "File is not in a Bazel repository")))
         (dir (or (bazel--external-repo-root apparent-name root)
                  (user-error "Root directory for repository %s not found"
                              apparent-name))))
    (dired dir))
  nil)

(defun bazel--read-apparent-repo-name ()
  "Prompt user for an external repository name, with completion."
  (declare (ftype (function () string)))
  ;; Exclude the empty (main) repository.
  (let ((completion-regexp-list (cons (rx anychar) completion-regexp-list)))
    (completing-read "Apparent repository name: "
                     (when-let* ((file (or buffer-file-name default-directory)))
                       ;; Compute repository root and mapping lazily.
                       (completion-table-dynamic
                        (lambda (_string)
                          (when-let* ((root (bazel--repo-root file)))
                            (bazel--repo-mapping root)))))
                     nil 'confirm-after-completion)))

;;;; ‘find-file-at-point’ support for ‘bazel-mode’

;; Since we match every filename, we want to come last.
(add-to-list 'ffap-alist (cons (rx anything) #'bazel-mode-ffap) :append)

(defun bazel-mode-ffap (filename)
  "Attempt to find FILENAME in all repositories.
This gets added to ‘ffap-alist’."
  (declare (ftype (function (string) (or string null))))
  (cl-check-type filename string)
  (when-let* ((this-file (or buffer-file-name default-directory))
              (main-root (bazel--repo-root this-file)))
    (let ((external-roots (bazel--external-repo-roots main-root)))
      (bazel--locate-file filename (cons main-root external-roots)))))

;;;; ‘find-file-at-point’ support for ‘bazelrc-mode’

(add-to-list 'ffap-string-at-point-mode-alist
             ;; By default the percent sign isn’t included in the list of
             ;; allowed filename characters, so this would miss %workspace%
             ;; names.
             (list #'bazelrc-mode "-_/.%[:alnum:]" "" ""))

(add-to-list 'ffap-alist (cons #'bazelrc-mode #'bazelrc-ffap))

(defun bazelrc-ffap (name)
  "Function for ‘ffap-alist’ in ‘bazelrc-mode’.
Look for an imported file with the given NAME."
  (declare (ftype (function (string) (or string null))))
  (cl-check-type name string)
  ;; https://bazel.build/run/bazelrc#imports
  (let ((case-fold-search nil)
        (search-spaces-regexp nil))
    (pcase name
      ((rx bos "%workspace%" (+ ?/) (let rest (+ nonl)))
       (when-let* ((source-file buffer-file-name)
                   (root (bazel--repo-root source-file)))
         (let ((file-name (expand-file-name rest root)))
           (and (file-exists-p file-name) file-name)))))))

;;;; Compilation support

;; Add an entry to ‘compilation-error-regexp-alist’.  Bazel errors are of the
;; form “SEVERITY: FILE:LINE:COLUMN: MESSAGE.”  We restrict the filename to the
;; most common characters to avoid matching too much.  In particular, Bazel
;; doesn’t allow spaces in filenames
;; (https://github.com/bazelbuild/bazel/issues/167), so we don’t have to look
;; for spaces here.  We generate the constant entry at compile time to make
;; loading a bit faster.
(add-to-list 'compilation-error-regexp-alist 'bazel)
(add-to-list 'compilation-error-regexp-alist-alist
             (eval-when-compile
               `(bazel
                 ,(rx bol
                      (or "ERROR" (group "WARNING") (group (or "DEBUG" "INFO")))
                      ": "
                      ;; This needs to at least match package names
                      ;; (https://bazel.build/concepts/labels#package-names).
                      ;; Bazel currently doesn’t allow spaces in filenames
                      ;; (https://github.com/bazelbuild/bazel/issues/167 and
                      ;; https://github.com/bazelbuild/bazel/issues/374), so we
                      ;; don’t include spaces here either.  We do allow
                      ;; non-ASCII alphanumeric characters, because they could
                      ;; be part of the repository directory name.
                      ;;
                      ;; This also needs to account for Windows-style file names,
                      ;; which might need to account for the current drive, and
                      ;; will start with something like "C:/".
                      (group (optional (any (?A . ?Z) (?a . ?z)) ":/")
                             (+ (any alnum ?/ ?- ?. ?_))
                             (or (seq "/BUILD" (? ".bazel"))
                                 (seq (+ (any alnum ?- ?. ?_)) ".bzl")))
                      ?: (group (+ digit)) ?: (group (+ digit)) ": ")
                 3 4 5 (1 . 2))))

(add-hook 'compilation-mode-hook #'bazel-set-up-compilation)
(add-hook 'compilation-minor-mode-hook #'bazel-set-up-compilation)

(defun bazel-set-up-compilation ()
  "Set up compilation mode for Bazel output.
Add support for --attempt_to_print_relative_paths by adding the
repository root to ‘compilation-search-path’.  This function gets added
to ‘compilation-mode-hook’ and ‘compilation-minor-mode-hook’.
See Info node ‘(emacs) Compilation Mode’."
  (declare (ftype (function () null)))
  (when-let* ((dir (or compilation-directory default-directory))
              (root (bazel--repo-root dir)))
    (setq-local compilation-search-path (cons root compilation-search-path)))
  nil)

(add-hook 'compilation-finish-functions #'bazel-finish-compilation)

(cl-defstruct (bazel--visibility-error
               (:constructor nil)
               (:constructor bazel--make-visibility-error)
               (:copier nil))
  "Represents a missing Bazel target visibility."
  (source nil :read-only t :type string
          :documentation "The target that should be made visible.")
  (destination nil :read-only t :type string
               :documentation "The target requiring the missing visibility.")
  (begin nil :read-only t :type marker
         :documentation "Marker for the beginning of the error message.")
  (end nil :read-only t :type marker
       :documentation "Marker for the end of the error message."))

(defun bazel-finish-compilation (buffer message)
  "Parse Bazel build output in BUFFER.
If the option ‘bazel-display-coverage’ is non-nil and there are
references to coverage results in BUFFER, attempt to display the
line coverage status in buffers that are visiting files with
coverage information.  If the option ‘bazel-fix-visibility’ is
non-nil, attempt to add missing target visibility attributes
using Buildozer.  MESSAGE is the status message for the Bazel
process exit; \"finished\\n\" if Bazel completed successfully.
This function is suitable for ‘compilation-finish-functions’."
  (declare (ftype (function (buffer string) null)))
  (cl-check-type buffer buffer)
  (cl-check-type message string)
  (when (and bazel-display-coverage (buffer-live-p buffer)
             (string-equal message "finished\n"))
    (with-current-buffer buffer
      (let ((case-fold-search (file-name-case-insensitive-p default-directory))
            (search-spaces-regexp nil)
            (remote (file-remote-p default-directory))
            (files ()))
        (when (or (not remote) (eq bazel-display-coverage t))
          ;; First collect potential coverage files.  If there are none (typical
          ;; case), we don’t have to hit the filesystem.
          (save-excursion
            (goto-char (point-min))
            ;; Parse Bazel output.  It’s supposed to be stable and easy to
            ;; parse, cf. https://bazel.build/run/scripts#parsing-output.  We
            ;; assume that coverage instrumentation files are always called
            ;; “coverage.dat”.
            (while (re-search-forward
                    (rx bol "  " (group ?/ (+ nonl) "/coverage.dat") eol)
                    nil t)
              (let ((file (match-string-no-properties 1)))
                ;; The coverage files are external filenames, so quote them (to
                ;; avoid clashes with filename handlers) and make them remote if
                ;; necessary.
                (push (concat remote (file-name-quote file)) files)))))
        ;; Only continue if we’re in a Bazel repository.
        (when-let* (files (root (bazel--repo-root default-directory)))
          ;; COVERAGE maps buffers to hashtables that in turn map line numbers
          ;; to ‘bazel--coverage’ structures.  We first collect coverage
          ;; information into this hashtable to correctly deal with duplicate
          ;; file sections.
          (let ((coverage (make-hash-table :test #'eq)))
            (dolist (file files)
              (with-temp-buffer
                ;; Don’t bail out if the coverage file can’t be read.  Maybe it
                ;; has already been garbage-collected.
                (ignore-error file-missing (insert-file-contents file))
                (bazel--parse-coverage root coverage)))
            (maphash #'bazel--display-coverage coverage))))))
  (when (and bazel-fix-visibility (string-prefix-p "exited abnormally" message))
    (with-current-buffer buffer
      (let ((case-fold-search nil)
            (search-spaces-regexp nil)
            (errors ()))
        (save-excursion
          ;; First search for error messages concerning visibility.  If there
          ;; are none (typical case), we don’t have to hit the filesystem.
          (goto-char (point-min))
          (while (re-search-forward
                  (rx bol "ERROR: " (+ (any alnum ?/ ?- ?. ?_)) ?:
                      (+ digit) ?: (+ digit) ": "
                      (group
                       (+ nonl) "Visibility error:\n"
                       (or "target" "alias") " '"
                       (group (+ (any "a-z" "A-Z" "0-9"
                                      ?- "!%@^_` #$&()*+,;<=>?[]{|}~/.:")))
                       "' "
                       (? "referring to target '"
                          (+ (any "a-z" "A-Z" "0-9"
                                  ?- "!%@^_` #$&()*+,;<=>?[]{|}~/.:"))
                          "' ")
                       "is not visible from\n"
                       "target '"
                       (group (+ (any "a-z" "A-Z" "0-9"
                                      ?- "!%@^_` #$&()*+,;<=>?[]{|}~/.:")))
                       "'" eol))
                  nil t)
            (let ((source (match-string-no-properties 3))
                  (destination (match-string-no-properties 2))
                  (begin (match-beginning 1))
                  (end (match-end 1)))
              (when-let* ((source (bazel--parse-label source))
                          (destination (bazel--parse-label destination)))
                ;; Bail out if labels are unexpectedly relative (i.e. have no
                ;; package), or if the affected target belongs to an external
                ;; repository.
                (and (stringp (bazel--label-package source))
                     (stringp (bazel--label-package destination))
                     (member (bazel--label-repository destination) '(nil ""))
                     (push (bazel--make-visibility-error
                            :source source
                            :destination destination
                            :begin (copy-marker begin t)
                            :end (copy-marker end nil))
                           errors))))))
        ;; Only continue if we’re in a Bazel repository.
        (when-let* (errors (root (bazel--repo-root default-directory)))
          (cl-flet ((act (error) (bazel--add-visibility root error)))
            (map-y-or-n-p #'bazel--visibility-prompt #'act (nreverse errors)
                          '("visibility error" "visibility errors"
                            "add required visibility")))))))
  nil)

(cl-defstruct (bazel--coverage (:constructor bazel--make-coverage)
                               (:copier nil))
  "Coverage information for a single line."
  (hits nil
        :type natnum
        :documentation "Number of times this line was hit.")
  (blocks nil
          :type (or null hash-table)
          :documentation "Hashtable mapping block indices to
hashtables mapping branch indices to branch hit counts (or nil,
for unevaluated blocks)."))

(defun bazel--parse-coverage (root coverage)
  "Parse coverage information in the current buffer.
ROOT is the Bazel repository root directory.  COVERAGE is a
hashtable that maps buffers to hashtables that in turn map line
numbers ‘bazel--coverage’ structures.  The function walks over
the coverage information in the current buffer and fills in
COVERAGE."
  (declare (ftype (function (string hashtable) null)))
  ;; See the manual page of ‘geninfo’ for a description of the coverage format.
  (let ((case-fold-search nil)
        (search-spaces-regexp nil))
    (while (re-search-forward (rx bol "SF:" (group (+ nonl)) eol) nil t)
      (let ((begin (line-beginning-position 2))
            (file (expand-file-name (match-string-no-properties 1) root))
            ;; DATA is a hashtable mapping line numbers to ‘bazel--coverage’
            ;; structures for the current file.  It’s initialized lazily.
            (data nil))
        (when-let* ((end (re-search-forward (rx bol "end_of_record" eol) nil t))
                    ;; Only collect coverage for files that are visited in some
                    ;; buffer.
                    (buffer (find-buffer-visiting file)))
          ;; Collect line coverage data.
          (goto-char begin)
          (while (re-search-forward (rx bol "DA:" (group (+ digit)) ?,
                                        (group (+ digit)) (? ?, (+ nonl)) eol)
                                    end t)
            (let ((line (bazel--match-natnum 1))
                  (hits (bazel--match-natnum 2)))
              (setq data (or (gethash buffer coverage)
                             (puthash buffer (make-hash-table :test #'eql)
                                      coverage)))
              (if-let* ((info (gethash line data)))
                  (cl-incf (bazel--coverage-hits info) hits)
                (puthash line (bazel--make-coverage :hits hits) data))))
          ;; Collect branch coverage data, but only if we have any coverage data
          ;; for this buffer.
          (when data
            (goto-char begin)
            (while (re-search-forward (rx bol "BRDA:"
                                          (group (+ digit)) ?, ; line number
                                          (group (+ digit)) ?, ; block number
                                          (group (+ digit)) ?, ; branch number
                                          (or ?- (group (+ digit))) ; taken
                                          eol)
                                      end t)
              (let* ((line (bazel--match-natnum 1))
                     (block (bazel--match-natnum 2))
                     (branch (bazel--match-natnum 3))
                     (executedp (match-beginning 4))
                     (taken (and executedp (bazel--match-natnum 4))))
                ;; Ignore branch coverage for uncovered lines.
                (when-let* ((coverage (gethash line data)))
                  (let* ((blocks (or (bazel--coverage-blocks coverage)
                                     (setf (bazel--coverage-blocks coverage)
                                           (make-hash-table :test #'eql))))
                         (branches (or (gethash block blocks)
                                       (puthash block
                                                (make-hash-table :test #'eql)
                                                blocks)))
                         (previous (gethash branch branches))
                         (new (if (and previous taken)
                                  (+ previous taken)
                                (or previous taken))))
                    (puthash branch new branches))))))
          (goto-char end)))))
  nil)

(defun bazel--match-natnum (index)
  "Return the natural number matched by the subgroup INDEX.
Return 0 if the subgroup match isn’t an integer."
  (declare (ftype (function (integer) integer))
           (side-effect-free t))
  (cl-check-type index natnum)
  (cl-the natnum (string-to-number (match-string-no-properties index))))

(defun bazel--display-coverage (buffer coverage)
  "Add overlays for coverage information in BUFFER.
COVERAGE is a hashtable mapping line numbers to ‘bazel--coverage’
structures.  Remove existing coverage overlays first."
  (declare (ftype (function (buffer hashtable) null)))
  (cl-check-type buffer buffer)
  (cl-check-type coverage hash-table)
  (let ((pairs ())
        (runs ())
        (some-branch-coverage nil)
        (margin-width 20))
    (maphash
     (lambda (line coverage)
       (cl-check-type line natnum)
       (cl-check-type coverage bazel--coverage)
       (let ((face (if (cl-plusp (bazel--coverage-hits coverage))
                       'bazel-covered-line
                     'bazel-uncovered-line))
             (branches (when-let* ((blocks (bazel--coverage-blocks coverage)))
                         (bazel--branch-coverage-string blocks))))
         (push (list line face branches) pairs)))
     coverage)
    (cl-callf sort pairs #'car-less-than-car)
    ;; The Emacs Lisp manual cautions that overlays don’t scale well; see Info
    ;; node ‘(elisp) Overlays’.  Therefore, we create as few overlays as
    ;; possible by grouping consecutive lines with identical coverage status
    ;; into runs.
    (while pairs
      (cl-loop with (i . f) = (car pairs)
               for tail on (cdr pairs)
               for (j . g) = (car tail)
               for k from (1+ i)  ; expected line number for the next element
               while (and (equal f g) (eql j k))  ; stop as soon as run ends
               finally (push (list f i (1- k)) runs) (setq pairs tail)))
    (cl-callf nreverse runs)
    (with-current-buffer buffer
      (save-excursion
        (without-restriction
          ;; ‘line-beginning-position’ and ‘line-end-position’ below count lines
          ;; starting from the current line, so to be able to use absolute line
          ;; numbers from ‘coverage.dat’, we need to go to the very beginning of
          ;; the buffer.
          (goto-char (point-min))
          ;; See remark at the bottom of Info node ‘(elisp) Managing Overlays’.
          (overlay-recenter (point-max))
          ;; We first remove existing coverage overlays because they are likely
          ;; stale.
          (bazel--remove-coverage-overlays)
          (cl-loop for ((face branches) i j) in runs
                   ;; Choose overlay positions and stickiness so that inserting
                   ;; text before or after a run doesn’t appear to extend the
                   ;; covered region.
                   for o = (make-overlay (line-beginning-position i)
                                         (line-end-position j)
                                         buffer :front-advance)
                   do
                   ;; Add ‘category’ property to find the overlays later (see
                   ;; ‘bazel-remove-coverage-display’).
                   (overlay-put o 'category 'bazel-coverage)
                   (overlay-put o 'face face)
                   (when branches
                     (bazel--add-left-margin
                      (truncate-string-to-width branches margin-width
                                                nil nil "…")
                      o)
                     (setq some-branch-coverage t)))))
      (when (and some-branch-coverage (< left-margin-width margin-width))
        (setq left-margin-width margin-width)
        (bazel--update-margin-display))))
  nil)

(defun bazel--branch-coverage-string (block-table)
  "Return a branch coverage information string for BLOCK-TABLE.
BLOCK-TABLE must be a hashtable mapping block indices to
hashtables mapping branch indices to branch hit counts (or nil,
for unevaluated blocks).  The returned string is suitable for
display in the buffer margins.  Return nil if there’s no branch
coverage data in BLOCK-TABLE.
See Info node ‘(elisp) Display Margins’."
  (declare (ftype (function (hashtable) (or string null))))
  (cl-check-type block-table hash-table)
  ;; Extract block and branch information into association lists, and sort them
  ;; for stability.
  (let ((block-list ())
        (plus (propertize "+" 'face 'bazel-covered-line))
        (minus (propertize "−" 'face 'bazel-uncovered-line)))
    (maphash
     (lambda (block-index branch-table)
       (cl-check-type block-index natnum)
       (cl-check-type branch-table hash-table)
       (let ((branch-list ())
             (executedp nil))
         (maphash
          (lambda (branch-index hits)
            (cl-check-type branch-index natnum)
            (cl-check-type hits (or null natnum))
            (push (cons branch-index hits) branch-list)
            (when hits (setq executedp t)))
          branch-table)
         ;; Ignore blocks that weren’t executed at all.
         (when executedp
           ;; Sort by branch index, then drop the arbitrary branch indices.  We
           ;; display branch coverage similar to the output of ‘geninfo’: a plus
           ;; sign for a covered branch, a minus sign for an uncovered branch,
           ;; and a question mark for a branch in a basic block that was never
           ;; executed.  The latter case shouldn’t really happen in practice
           ;; since we drop unexecuted blocks in ‘bazel--parse-coverage’.
           (let ((string (cl-loop for (_ . hits) in (sort branch-list
                                                          #'car-less-than-car)
                                  concat (cl-case hits
                                           ((nil) "?")
                                           (0 minus)
                                           (otherwise plus)))))
             (push (cons block-index string) block-list)))))
     block-table)
    (when block-list
      ;; Sort by block index, then drop the arbitrary block indices.
      (mapconcat #'cdr (sort block-list #'car-less-than-car) " "))))

(defun bazel--add-left-margin (string overlay)
  "Add STRING to the left margin of the current buffer.
Use OVERLAY to attach margin properties.  Don’t alter the display
of the main buffer text.
See Info node ‘(elisp) Display Margins’."
  (declare (ftype (function (string overlay) null)))
  (cl-check-type string string)
  (cl-check-type overlay overlay)
  (overlay-put overlay 'before-string
               (propertize "unused"  ; must be nonempty
                           ;; Don’t inherit face from surrounding text.
                           'face 'default
                           'display `((margin left-margin) ,string)))
  nil)

(defun bazel-remove-coverage-display ()
  "Remove all Bazel coverage display in the current buffer.
If the current buffer is narrowed, only act on the accessible
portion."
  (declare (ftype (function () null)))
  (interactive)
  (bazel--remove-coverage-overlays)
  (unless (eq left-margin-width 0)
    (kill-local-variable 'left-margin-width)
    (bazel--update-margin-display))
  nil)

;; Default overlay properties.
(put 'bazel-coverage 'priority 10)
(put 'bazel-coverage 'evaporate t)

(defun bazel--remove-coverage-overlays ()
  "Remove line coverage overlays in the current buffer."
  (declare (ftype (function () null)))
  (remove-overlays (point-min) (point-max) 'category 'bazel-coverage)
  nil)

(defun bazel--update-margin-display ()
  "Announce margin change in the current buffer to Emacs.
See Info node ‘(elisp) Display Margins’."
  (declare (ftype (function () null)))
  (let ((buffer (current-buffer)))
    (dolist (window (get-buffer-window-list buffer nil t))
      (set-window-buffer window buffer)))
  nil)

(defun bazel--visibility-prompt (error)
  "Return a prompt for the user whether to fix a visibility error.
ERROR is an object of type ‘bazel--visibility-error’ describing the
missing visibility.  Depending on the value of the user option
‘bazel-fix-visibility’, return a prompt for ‘y-or-n-p’ and temporarily
highlight the error message."
  (declare (ftype (function (bazel--visibility-error) (or string boolean))))
  (cl-check-type error bazel--visibility-error)
  (cl-case bazel-fix-visibility
    ((nil) nil)
    (ask (let* ((source (bazel--visibility-error-source error))
                (src-repo (bazel--label-repository source))
                (src-package (bazel--label-package source))
                (destination (bazel--visibility-error-destination error))
                (value (bazel--canonical
                        (bazel--make-label src-repo src-package "__pkg__")))
                (canonical (bazel--canonical destination))
                (begin (bazel--visibility-error-begin error))
                (end (bazel--visibility-error-end error))
                (buffer (marker-buffer begin)))
           (when (buffer-live-p buffer)
             (display-buffer buffer)
             (with-current-buffer buffer
               (pulse-momentary-highlight-region begin end)))
           (format-message "Make %s visible to %s? " value canonical)))
    (t t)))

(defun bazel--add-visibility (root error)
  "Fix a Bazel visibility error.
ROOT identifies the root directory of the current repository.  ERROR is
an object of type ‘bazel--visibility-error’ describing the missing
visibility.  Use Buildozer (the ‘bazel-buildozer-command’) to change the
visibility of the affected BUILD file."
  (declare (ftype (function (string bazel--visibility-error) null)))
  (cl-check-type root string)
  (cl-check-type error bazel--visibility-error)
  (let* ((source (bazel--visibility-error-source error))
         (src-repo (bazel--label-repository source))
         (src-package (bazel--label-package source))
         (destination (bazel--visibility-error-destination error))
         (dest-repo (bazel--label-repository destination))
         (dest-package (bazel--label-package destination))
         (value (bazel--canonical
                 (bazel--make-label src-repo src-package "__pkg__")))
         (canonical (bazel--canonical destination)))
    ;; We need to save the BUILD file first so that Buildozer doesn’t
    ;; stomp over unsaved changes.
    (bazel--save-build-file root dest-repo dest-package)
    (let ((output (get-buffer-create "*Buildozer*"))
          (command `(,@bazel-buildozer-command
                     "--" ,(concat "add visibility " value)
                     ,canonical)))
      (if (eq 0 (apply #'process-file
                       (car command) nil output nil (cdr command)))
          (message "Made %s visible to %s" value canonical)
        (temp-buffer-window-show output))))
  nil)

(defun bazel--save-build-file (root apparent-repo package)
  "Save the buffer visiting the BUILD file for PACKAGE.
ROOT is the repository root directory of the current repository, and
APPARENT-REPO is the apparent name of the repository containing PACKAGE.
If APPARENT-REPO is nil, use the repository rooted at ROOT."
  (declare (ftype (function (string (or null string) string) null)))
  (cl-check-type root string)
  (cl-check-type apparent-repo (or null string))
  (cl-check-type package string)
  (when-let* ((external-root (bazel--external-repo-root apparent-repo root))
              (build-file (bazel--locate-build-file
                           (expand-file-name package external-root))))
    (save-some-buffers nil (lambda ()
                             (when-let* ((file-name buffer-file-truename))
                               (file-equal-p file-name build-file)))))
  nil)

;;;; Imenu support

(defun bazel-mode-create-index ()
  "Return an Imenu index for the rule targets defined in the current buffer.
This function is useful as ‘imenu-create-index-function’ for
‘bazel-build-mode’, ‘bazel-workspace-mode’, and
‘bazel-module-mode’.  See Info node ‘(elisp) Imenu’ for details."
  (declare (ftype (function () list)))
  (save-excursion
    (without-restriction
      (goto-char (point-min))
      (let ((case-fold-search nil)
            (search-spaces-regexp nil)
            (index ()))
        ;; Heuristic: We search for “name” attributes as they would show in
        ;; typical BUILD files.  That’s not 100% correct, but doesn’t rely on
        ;; external processes and should work fine in common cases.
        (while (re-search-forward
                ;; The target pattern isn’t the same as
                ;; https://bazel.build/concepts/labels#target-names (we don’t
                ;; allow quotation marks in target names), but should be good
                ;; enough here.
                (rx symbol-start "name" (* blank) ?= (* blank)
                    (group (any "\"'"))
                    (group (+ (any "a-z" "A-Z" "0-9"
                                   ?- "!%@^_` #$&()*+,;<=>?[]{|}~/.")))
                    (backref 1))
                nil t)
          (let ((name (match-string-no-properties 2)))
            (unless (python-syntax-comment-or-string-p)
              (let ((pos (save-excursion
                           (python-nav-beginning-of-statement)
                           (if imenu-use-markers (point-marker) (point)))))
                (push (cons name pos) index)))))
        (nreverse index)))))

(defun bazel-current-target-name ()
  "Return the name of the Bazel rule target defined at point.
Return nil if not inside a Bazel rule target definition."
  (declare (ftype (function () (or string null))))
  (let ((case-fold-search nil)
        (search-spaces-regexp nil)
        (bound (save-excursion (python-nav-end-of-statement) (point))))
    (save-excursion
      (python-nav-beginning-of-statement)
      (cl-block nil
        (while (re-search-forward
                ;; The target pattern isn’t the same as
                ;; https://bazel.build/concepts/labels#target-names (we don’t
                ;; allow quotation marks in target names), but should be good
                ;; enough here.
                (rx symbol-start "name" (* blank) ?= (* blank)
                    (group (any "\"'"))
                    (group (+ (any "a-z" "A-Z" "0-9"
                                   ?- "!%@^_` #$&()*+,;<=>?[]{|}~/.")))
                    (backref 1))
                bound t)
          (let ((name (match-string-no-properties 2)))
            (unless (python-syntax-comment-or-string-p)
              (cl-return name))))))))

(define-obsolete-function-alias 'bazel-mode-current-rule-name
  #'bazel-current-target-name "2026-04-16")

(defun bazel-mode-extract-function-name ()
  "Return the name of the Starlark function at point.
Return nil if no name was found.  This function is useful as
‘imenu-extract-index-name-function’ for ‘bazel-starlark-mode’."
  (declare (ftype (function () (or string null))))
  (let ((case-fold-search nil)
        (search-spaces-regexp nil))
    (and (looking-at python-nav-beginning-of-defun-regexp)
         (match-string-no-properties 1))))

;;;; Speedbar

(with-eval-after-load 'speedbar
  (speedbar-add-supported-extension (rx "BUILD" (? ".bazel"))))

(declare-function speedbar-add-supported-extension "speedbar" (extension))

;;;; Project integration

;; We add ourselves with relatively low priority because we don’t have an
;; optimized ‘project-files’ implementation.  Other project functions with
;; potentially optimized implementations should get a chance to run first.
(add-hook 'project-find-functions #'bazel-find-project 20)

;; This structure is marked ‘:noinline’ because it’s public, and inlining
;; accessors would break clients that are compiled against a version with an
;; incompatible layout.
(cl-defstruct (bazel-workspace :noinline)
  "Represents a Bazel repository."
  ;; This structure ought to be called ‘bazel-repository’, but we stick to the
  ;; old name since it’s public.
  (root nil
        :read-only t
        :type string
        :documentation "The repository root directory."))

(defun bazel-find-project (directory)
  "Find a Bazel repository for the given DIRECTORY.
Return nil if outside a Bazel repository or a project instance for
the containing repository.  This function is suitable for
‘project-find-functions’."
  (declare (ftype (function (string) (or bazel-workspace null))))
  (cl-check-type directory string)
  (when-let* ((root (bazel--repo-root directory)))
    (make-bazel-workspace :root root)))

(cl-defmethod project-root ((project bazel-workspace))
  "Return the primary root directory of the Bazel repository PROJECT."
  (bazel-workspace-root project))

(cl-defmethod project-external-roots ((project bazel-workspace))
  "Return the external repository roots of the Bazel repository PROJECT."
  (bazel--external-repo-roots (bazel-workspace-root project)))

(cl-defmethod project-ignores ((project bazel-workspace) dir)
  "Return glob patterns for files to be ignored in a Bazel repository PROJECT.
Ignore the convenience symbolic links and directories listed in
.bazelignore.  PROJECT refers to a Bazel repository, and DIR is
the Bazel repository directory to consider.
See URL ‘https://bazel.build/run/bazelrc#bazelignore’."
  `(,@(bazel--bazelignore-patterns (bazel-workspace-root project))
    "./bazel-*"
    ,@(cl-call-next-method project dir)))

(defun bazel--bazelignore-patterns (repo-root)
  "Parse a .bazelignore file in REPO-ROOT.
REPO-ROOT is the directory or file name of a Bazel repository root
directory.
Return a list of glob patterns for ‘project-ignores’.
Return nil if no .bazelignore file exists."
  (declare (ftype (function (string) list)))
  (cl-check-type repo-root string)
  (with-temp-buffer
    ;; Bazel always treats .bazelignore files as UTF-8,
    ;; cf. https://github.com/bazelbuild/bazel/blob/09c621e4cf5b968f4c6cdf905ab142d5961f9ddc/src/main/java/com/google/devtools/build/lib/skyframe/IgnoredPackagePrefixesFunction.java#L52.
    (let ((coding-system-for-read 'utf-8)
          (format-alist nil)
          (after-insert-file-functions nil)
          (inhibit-modification-hooks t)
          (bazelignore-file (expand-file-name ".bazelignore" repo-root))
          (patterns ()))
      ;; It’s not a critical error if the .bazelignore file doesn’t exist or we
      ;; can’t read it.
      (ignore-error file-error (insert-file-contents bazelignore-file))
      ;; Replicate behavior of
      ;; https://github.com/bazelbuild/bazel/blob/09c621e4cf5b968f4c6cdf905ab142d5961f9ddc/src/main/java/com/google/devtools/build/lib/skyframe/IgnoredPackagePrefixesFunction.java#L122-L127.
      (while (not (eobp))
        (unless (or (eolp) (eq (following-char) ?#))
          ;; This glob pattern isn’t quite correct if the line contains
          ;; wildcard characters, but we have no way to escape them.
          (push (concat "./" (file-name-as-directory
                              (buffer-substring-no-properties
                               (point) (line-end-position))))
                patterns))
        (forward-line))
      (nreverse patterns))))

;;;; Commands to build and run code using Bazel

;;;###autoload
(defun bazel-build (target)
  "Build a Bazel TARGET."
  (declare (ftype (function (string) null)))
  (interactive (list (bazel--read-target-pattern "Build target" nil)))
  (cl-check-type target string)
  (bazel--run-bazel-command "build" target)
  nil)

;;;###autoload
(defun bazel-compile-current-file ()
  "Compile the file that the current buffer visits with Bazel."
  (declare (ftype (function () null)))
  (interactive)
  (let* ((file-name (or buffer-file-name
                        (user-error "Buffer doesn’t visit a file")))
         ;; “bazel build --compile_one_dependency” accepts file names relative
         ;; to the current directory.
         (relative-name (file-relative-name file-name)))
    (bazel--compile "build" "--compile_one_dependency" "--" relative-name))
  nil)

;;;###autoload
(defun bazel-run (target)
  "Build and run a Bazel TARGET."
  (declare (ftype (function (string) null)))
  (interactive (list (bazel--read-target-pattern "Run target" nil)))
  (cl-check-type target string)
  (bazel--run-bazel-command "run" target)
  nil)

;;;###autoload
(defun bazel-test (target)
  "Build and run a Bazel test TARGET."
  (declare (ftype (function (string) null)))
  (interactive (list (bazel--read-target-pattern "Test target" :only-tests)))
  (cl-check-type target string)
  (bazel--run-bazel-command "test" target)
  nil)

;;;###autoload
(defun bazel-test-at-point ()
  "Run the test case at point."
  (declare (ftype (function () null))
           (interactive-only t))
  (interactive)
  (let* ((source-file (or buffer-file-name
                          (user-error "Buffer doesn’t visit a file")))
         (root (or (bazel--repo-root source-file)
                   (user-error "File is not in a Bazel repository")))
         (dir (or (bazel--package-dir source-file root)
                  (user-error "File is not in a Bazel package")))
         (package (or (bazel--package-name dir root)
                      (user-error "File is not in a Bazel package")))
         (build-file (or (bazel--locate-build-file dir)
                         (user-error "No BUILD file found")))
         (relative-file (file-relative-name source-file dir))
         (case-fold-file (file-name-case-insensitive-p source-file))
         (target (or (bazel--consuming-target build-file relative-file
                                              case-fold-file :only-tests)
                     (user-error "No rule target for file %s found"
                                 relative-file)))
         (name
          (or (run-hook-with-args-until-success 'bazel-test-at-point-functions)
              (user-error "Point is not on a test case"))))
    (bazel--compile "test" (concat "--test_filter=" name) "--"
                    (bazel--canonical (bazel--make-label nil package target))))
  nil)

;;;###autoload
(defun bazel-coverage (target)
  "Run Bazel test TARGET with coverage instrumentation enabled."
  (declare (ftype (function (string) null)))
  (interactive (list (bazel--read-target-pattern "Test target" :only-tests)))
  (cl-check-type target string)
  (bazel--run-bazel-command "coverage" target)
  nil)

(defun bazel--run-bazel-command (command target-pattern)
  "Run Bazel tool with given COMMAND on the given TARGET-PATTERN.
COMMAND is a Bazel command such as \"build\" or \"run\"."
  (declare (ftype (function (string string) null)))
  (cl-check-type command string)
  (cl-check-type target-pattern string)
  (bazel--compile command "--" target-pattern)
  nil)

(defun bazel--compile (command &rest args)
  "Run Bazel in a Compilation buffer with the given COMMAND and ARGS.
Insert command options from ‘bazel-command-options’ between
COMMAND and ARGS."
  (declare (ftype (function (string &rest string) null)))
  (compile (mapconcat #'shell-quote-argument
                      (append bazel-command (list command)
                              bazel-command-options args)
                      " "))
  nil)

(defvar bazel-target-history nil
  "History for Bazel target pattern completion.
See Info node ‘(elisp) Minibuffer History’.")

(defun bazel--read-target-pattern (prompt only-tests)
  "Read a Bazel build target pattern from the minibuffer.
PROMPT is the minibuffer prompt without trailing colon; it is run
through ‘format-prompt’.  If ONLY-TESTS is non-nil, look only for test
targets."
  (declare (ftype (function (string t) string)))
  (cl-check-type prompt string)
  (let* ((file-name
          (or buffer-file-name default-directory
              (user-error "Buffer doesn’t visit a file or directory")))
         (repo-root (or (bazel--repo-root file-name)
                        (user-error "File is not in a Bazel repository")))
         (dir (or (bazel--package-dir file-name repo-root)
                  (user-error "File is not in a Bazel package")))
         (package-name (or (bazel--package-name dir repo-root)
                           (user-error "File is not in a Bazel package")))
         (table (bazel--target-completion-table :pattern only-tests))
         (default (bazel--target-completion-default
                   buffer-file-name repo-root package-name only-tests)))
    (completing-read (format-prompt prompt default) table nil nil nil
                     'bazel-target-history default)))

(defun bazel--target-completion-default (source-file root package only-tests)
  "Return default completion target for SOURCE-FILE.
ROOT is the repository root directory, and PACKAGE is the package
name.  If ONLY-TESTS is non-nil, look only for test targets.
Return nil if SOURCE-FILE is nil or no suitable default target
was found."
  (declare (ftype (function ((or string null) string string t)
                            (or string null))))
  (cl-check-type source-file (or string null))
  (cl-check-type root string)
  (cl-check-type package string)
  (when source-file
    (let* ((dir (file-name-as-directory (expand-file-name package root)))
           (relative-file (file-relative-name source-file dir))
           (case-fold-file (file-name-case-insensitive-p source-file)))
      (when-let* ((build-file (bazel--locate-build-file dir))
                  (target (bazel--consuming-target build-file relative-file
                                                   case-fold-file only-tests)))
        (bazel--canonical (bazel--make-label nil package target))))))

;;;; Language-specific support

(defun bazel-c++-mode-hook ()
  "This function is obsolete and does nothing."
  (declare (ftype (function () null))
           (obsolete "it does nothing." "0.2.0"))
  nil)

(defun bazel-c++-test-at-point ()
  "Return the name of the C++ test at point.
Useful for ‘bazel-test-at-point-functions’.
See URL ‘https://google.github.io/googletest/primer.html’."
  (declare (ftype (function () (or string null))))
  (when (derived-mode-p #'c++-mode)
    (save-excursion
      (let ((case-fold-search nil)
            (search-spaces-regexp nil))
        (and (beginning-of-defun)
             ;; Right now we only support Googletest.  See
             ;; https://google.github.io/googletest/primer.html.
             (looking-at (rx bol (or "TEST" "TEST_F") (* (syntax whitespace))
                             ?\( (* (syntax whitespace))
                             (group (+ (or (syntax word) (syntax symbol))))
                             (* (syntax whitespace)) ?, (* (syntax whitespace))
                             (group (+ (or (syntax word) (syntax symbol))))
                             (* (syntax whitespace)) ?\)))
             ;; https://google.github.io/googletest/advanced.html#running-a-subset-of-the-tests.
             (concat (match-string-no-properties 1) "."
                     (match-string-no-properties 2)))))))

(defun bazel-go-mode-hook ()
  "This function is obsolete and does nothing."
  (declare (ftype (function () null))
           (obsolete "it does nothing." "0.2.0"))
  nil)

(defun bazel-go-test-at-point ()
  "Return the name of the Go test at point.
Useful for ‘bazel-test-at-point-functions’.
See URL ‘https://pkg.go.dev/testing’."
  (declare (ftype (function () (or string null))))
  (when (derived-mode-p 'go-mode)
    (save-excursion
      (let ((case-fold-search nil)
            (search-spaces-regexp nil))
        (and (beginning-of-defun)
             (looking-at (rx bol "func" (+ blank)
                             (group (or "Test" "Benchmark" "Example")
                                    ;; https://go.dev/ref/spec#Identifiers
                                    (* (any alnum ?_)))
                             (* blank) ?\())
             ;; Go interprets the filter as unanchored regular expression,
             ;; cf. https://pkg.go.dev/testing#hdr-Subtests_and_Sub_benchmarks.
             ;; So we anchor and quote the function name.  Don’t use
             ;; ‘regexp-quote’, since the Emacs and Go regular expression
             ;; syntaxes aren’t compatible.
             (concat "^\\Q" (match-string-no-properties 1) "\\E$"))))))

;;;; Debugging functions

(defun bazel-clear-caches ()
  "Clear all caches used by the ‘bazel’ library.
You can run this command if the ‘bazel’ library misbehaves due to stale
caches."
  (declare (ftype (function () null)))
  (interactive)
  (bazel--clear-repo-relative-name-cache)
  (bazel--clear-central-registry-cache)
  (bazel--clear-repo-mapping-cache)
  (bazel--unwatch-module-segments)
  nil)

;;;; Utility functions to work with Bazel repositories

(defun bazel--repo-root (file-name)
  "Find the root of the Bazel repository containing FILE-NAME.
If FILE-NAME is not in a Bazel repository, return nil.  Otherwise,
the return value is a directory name.  FILE-NAME can be a file or
directory name."
  (declare (ftype (function (string) (or string null))))
  (cl-check-type file-name string)
  (when-let* ((result (locate-dominating-file file-name #'bazel--repo-root-p)))
    (file-name-as-directory result)))

(defun bazel--repo-root-p (directory)
  "Return non-nil if DIRECTORY is a Bazel repository root directory.
DIRECTORY can be a directory or file name."
  (declare (ftype (function (string) t)))
  (cl-check-type directory string)
  (cl-loop
   for marker in '("MODULE.bazel" "REPO.bazel" "WORKSPACE" "WORKSPACE.bazel")
   thereis (file-exists-p (expand-file-name marker directory))))

(defvar bazel--repo-relative-name (make-hash-table :test #'equal)
  "Cache for the function ‘bazel--repo-relative-name’.
Maps filenames to their equivalents relative to the Bazel
repository root.")

(defun bazel--repo-relative-name (file)
  "Return FILE as relative to its Bazel repository root.
Return nil if FILE is not in a Bazel repository.  If
‘non-essential’ is non-nil, avoid hitting the filesystem;
instead, look up FILE in a cache, so the results might be stale."
  (declare (ftype (function (string) (or string null))))
  (cl-check-type file string)
  (let ((cache bazel--repo-relative-name))
    (if non-essential
        (gethash file cache)
      (puthash file
               (when-let* ((root (bazel--repo-root file)))
                 (file-relative-name file root))
               cache))))

(defun bazel--clear-repo-relative-name-cache ()
  "Clear the cache for repository-relative filenames."
  (declare (ftype (function () null)))
  (clrhash bazel--repo-relative-name)
  nil)

(defun bazel--package-dir (file-name repo-root)
  "Return the Bazel package directory for FILE-NAME under REPOSITORY-ROOT.
If FILE-NAME is not in a Bazel package, return nil.  FILE-NAME
and REPO-ROOT can be file or directory names."
  (declare (ftype (function (string string) (or string null))))
  (cl-check-type file-name string)
  (cl-check-type repo-root string)
  (locate-dominating-file file-name
                          (lambda (dir)
                            ;; Don’t search beyond repository root.
                            (and (file-in-directory-p dir repo-root)
                                 (bazel--package-dir-p dir)))))

(defun bazel--package-name (package-dir repo-root)
  "Return the Bazel package name for BUILD-FILE-DIR.
PACKAGE-DIR must be a Bazel package directory, i.e., it must contain a
BUILD file.  REPO-ROOT is the Bazel repository root directory.
PACKAGE-DIR and REPO-ROOT can be directory or file names."
  (declare (ftype (function (string string) (or string null))))
  (cl-check-type package-dir string)
  (cl-check-type repo-root string)
  (cond ((file-equal-p repo-root package-dir) "")
        ((file-in-directory-p package-dir repo-root)
         (let ((package-name (file-relative-name package-dir repo-root)))
           ;; Only return package-name if we can confirm it is the local
           ;; relative file name of a BUILD file.
           (and package-name
                (not (file-remote-p package-name))
                (not (file-name-absolute-p package-name))
                (not (string-prefix-p "." package-name))
                (directory-file-name package-name))))))

(defun bazel--package-dir-p (directory)
  "Return non-nil if DIRECTORY is a Bazel package directory.
This doesn’t check whether DIRECTORY is within a Bazel repository.
DIRECTORY can be a directory or file name."
  (declare (ftype (function (string) t)))
  (cl-check-type directory string)
  (and (file-directory-p directory)
       (bazel--locate-build-file directory)))

(defun bazel--external-repo-root (apparent-repo this-repo-root)
  "Return the repository root directory of an external repository.
APPARENT-REPO should be either the apparent name of an external
repository, or nil to refer to the repository rooted at THIS-REPO-ROOT.
THIS-REPO-ROOT should be the name or file name of the current repository
root directory, as returned by ‘bazel--repo-root’.  The return value is
a directory name or nil if the repository root directory can’t be
determined for any reason."
  (declare (ftype (function ((or null string) string) string)))
  (cl-check-type apparent-repo (or null string))
  (cl-check-type this-repo-root string)
  (cl-assert (not (and apparent-repo (string-empty-p apparent-repo))))
  (if apparent-repo
      ;; See https://bazel.build/remote/output-directories for some overview of
      ;; the Bazel directory layout.  Empirically, the directory
      ;; $(readlink ROOT/bazel-out)/../../../external/REPOSITORY is a symlink to
      ;; the repository root of the external repository with canonical name
      ;; REPOSITORY; see
      ;; https://bazel.build/remote/output-directories#layout-diagram.  Again,
      ;; this is a heuristic, and should work for the common case.  In
      ;; particular, we don’t want to shell out to “bazel info workspace” here,
      ;; because that might block indefinitely if another Bazel instance holds
      ;; the lock.  We don’t check whether the directory exists, because it’s
      ;; generated and cached when needed.
      (when-let* ((parent (bazel--external-repo-parent-dir this-repo-root))
                  (canonical (bazel--map-repo this-repo-root apparent-repo)))
        (file-name-as-directory (expand-file-name canonical parent)))
    (file-name-as-directory this-repo-root)))

(defun bazel--external-repo-parent-dir (root)
  "Return a directory name for the parent directory of the external repositories.
ROOT should be the name or file name of the main repository root
directory as returned by ‘bazel--repo-root’.  Return nil if the
external repository directory can’t be determined for any reason; but a
non-nil return value is no guarantee that the directory exists."
  (declare (ftype (function (string) (or string null))))
  (cl-check-type root string)
  ;; See the commentary in ‘bazel--external-repo’ for how to find external
  ;; repositories.
  (when-let* ((output-dir (file-chase-links (expand-file-name "bazel-out" root)))
              (main-exec-root (file-name-parent-directory output-dir))
              (exec-root (file-name-parent-directory main-exec-root))
              (output-base (file-name-parent-directory exec-root)))
    (file-name-as-directory (expand-file-name "external" output-base))))

(defun bazel--external-repo-roots (main-root)
  "Return the directory names of the external repository roots.
MAIN-ROOT should be the name or file name of the main repository
root directory as returned by ‘bazel--repo-root’."
  (declare (ftype (function (string) list)))
  (cl-check-type main-root string)
  (when-let* ((parent (bazel--external-repo-parent-dir main-root)))
    (let ((case-fold-search nil)
          (search-spaces-regexp nil))
      (mapcar
       (if (file-name-quoted-p main-root) #'file-name-quote #'identity)
       ;; If there’s no external repository directory, don’t signal an error.
       (ignore-error file-missing
         (directory-files
          parent :full
          ;; https://bazel.build/rules/lib/globals/module#parameters-8 states
          ;; that module names may only contain letters, numbers, underscores,
          ;; hyphens, and dots.  We also include the plus sign since it’s part
          ;; of canonical repository names.
          (rx bos (any ?+ "A-Z" "a-z") (* (any "+=._" "A-Z" "a-z" "0-9"))
              eos)))))))

(defun bazel--map-repo (repo-root apparent-name)
  "Map apparent to canonical repository name.
REPO-ROOT is the directory name or directory file name of a Bazel
repository, and APPARENT-NAME is the name of a repository as it appears
to the main repository in REPO-ROOT.  Return a heuristic for the
canonical repository name.  Neither the apparent nor the canonical name
start with ‘@’ signs."
  (declare (ftype (function (string string) string)))
  (cl-check-type repo-root string)
  (cl-check-type apparent-name string)
  (cl-assert (not (string-empty-p apparent-name)))
  (if-let* ((mapping (bazel--repo-mapping repo-root)))
      (gethash apparent-name mapping)
    ;; Normally, we shouldn’t get here.  Display a warning and try some
    ;; best-effort heuristics.
    (lwarn '(bazel map-repo) (if non-essential :debug :warning)
           "No mapping for repository %s in repository %s found"
           apparent-name (abbreviate-file-name repo-root))
    ;; The magic ‘bazel_tools’ repository typically maps to itself.
    (if (string-equal apparent-name "bazel_tools") "bazel_tools"
      ;; If all else fails, try the typical mapping: the canonical name is the
      ;; apparent name with a plus sign appended.
      (concat apparent-name "+"))))

(defvar bazel--repo-mappings (make-hash-table :test #'equal)
  "Cached repository mappings.
This is a two-level hashtable that maps repository root directory names
to hashtables mapping apparent repository names to canonical repository
names.  The mappings are always for the main repository.")

(defun bazel--repo-mapping (root)
  "Obtain the repository mapping for the main repository in ROOT.
ROOT is the directory name or directory file name of a Bazel repository.
Return a hashtable mapping apparent to canonical repository names, or
nil if the repository mapping can’t be determined."
  (declare (ftype (function (string) (or hash-table null))))
  (cl-check-type root string)
  ;; Canonicalize the directory to an absolute directory name.
  (let ((dir (file-name-as-directory (expand-file-name root))))
    (or (gethash dir bazel--repo-mappings)  ; try the cache first
        ;; If we’re performing an essential task, ask Bazel for the mapping.
        ;; Note that ‘bazel--fetch-repo-mapping’ will store the mapping in the
        ;; cache.
        (unless non-essential (bazel--fetch-repo-mapping dir))
        ;; If we got here, at least display a warning.
        (ignore (lwarn '(bazel repo-mapping) (if non-essential :debug :warning)
                       "Couldn’t determine repository mapping for repository %s"
                       (abbreviate-file-name root))))))

(define-error 'bazel--process-failed "Process failed")

(defun bazel--fetch-repo-mapping (root)
  "Obtain the repository mapping for the main repository in ROOT.
ROOT is the directory name or directory file name of a Bazel repository.
Return a hashtable mapping apparent to canonical repository names, or
nil if the repository mapping can’t be determined.  Unlike
‘bazel--repo-mapping’, this function always queries Bazel for the
repository mapping."
  (declare (ftype (function (string) (or hash-table null))))
  (cl-check-type root string)
  ;; Canonicalize the directory to an absolute directory name.
  (let ((dir (file-name-as-directory (expand-file-name root)))
        (command `(,@bazel-command
                   ,@(when non-essential
                       '("--noblock_for_lock" "--preemptible"))
                   "--quiet" "mod" "--lockfile_mode=off" "dump_repo_mapping"
                   ""))  ; "" denotes the main repository
        (message (format-message "Fetching repository mapping for %s..."
                                 (abbreviate-file-name root))))
    (condition-case error
        (with-delayed-message (0.2 message :temp)
          (with-temp-buffer
            (let* ((coding-system-for-read 'utf-8-unix)
                   (coding-system-for-write 'utf-8-unix)
                   (default-directory dir) ; run Bazel on the correct host
                   (status (apply #'process-file (car command) nil '(t nil) nil
                                  (cdr command))))
              (unless (eql status 0)
                (signal 'bazel--process-failed (list status)))
              ;; If possible, invalidate the cache entry whenever the
              ;; MODULE.bazel file or any of its segments change.
              (bazel--watch-module-segments dir)
              (goto-char (point-min))
              (puthash dir (cl-the hash-table (bazel--json-parse-buffer))
                       bazel--repo-mappings))))
      ((file-error bazel--process-failed)
       (lwarn '(bazel repo-mapping) (if non-essential :debug :warning)
              "Command %S in directory %s failed: %s"
              command (abbreviate-file-name dir)
              (error-message-string error))
       nil))))

(defvar bazel--module-segment-watches nil
  "List of file notification descriptors for MODULE.bazel segments.
Each element is a file notification descriptor returned by
‘file-notify-add-watch’.")

(defun bazel--watch-module-segments (dir)
  "Watch MODULE.bazel segments in DIR.
DIR should be the absolute directory name of a Bazel repository root.
Invalidate the cached repository mapping for DIR whenever the
MODULE.bazel file or any of its known segments change."
  ;; It would be too expensive to find and watch all possible segments, so only
  ;; search the root directory.
  (declare (ftype (function (string) null)))
  (cl-check-type dir string)
  (dolist (file (cons (expand-file-name "MODULE.bazel" dir)
                      (ignore-error file-error
                        (directory-files dir :full
                                         (rx bos (+ nonl) ?. "MODULE.bazel" eos)
                                         :nosort 10))))
    (ignore-error file-notify-error
      (push (file-notify-add-watch file '(change)
                                   #'bazel--invalidate-repo-mapping)
            bazel--module-segment-watches)))
  nil)

(defun bazel--unwatch-module-segments ()
  "Remove watches for all MODULE.bazel segments."
  (declare (ftype (function () null)))
  (mapc #'file-notify-rm-watch bazel--module-segment-watches)
  (setq bazel--module-segment-watches nil)
  nil)

(defun bazel--invalidate-repo-mapping (event)
  "Invalidate a repository mapping.
This is a file notification handler that gets called when a MODULE.bazel
file changes.  EVENT is a file notification event.
See Info node ‘(elisp) File Notifications’."
  (declare (ftype (function (cons) null)))
  (when-let* ((root (file-name-directory (caddr event))))
    ;; Canonicalize the directory to an absolute directory name.
    (remhash (file-name-as-directory (expand-file-name root))
             bazel--repo-mappings))
  nil)

(defun bazel--clear-repo-mapping-cache ()
  "Clear the repository mapping cache."
  (declare (ftype (function () nil)))
  (clrhash bazel--repo-mappings)
  nil)

;;;; Utility functions for target completion

(defun bazel--target-completion-table (pattern only-tests)
  "Return a completion table for Bazel targets and target patterns.
See URL ‘https://bazel.build/run/build#specifying-build-targets’
for a description of target patterns.  Completion starts with the
package in ‘default-directory’.  Return a completion table that
can be passed to ‘completing-read’.  See Info node ‘(elisp) Basic
Completion’ for more information about completion tables.  The
completion is not exact and only includes potential packages and
rule targets.  If PATTERN is non-nil, complete target patterns and skip
files.  If ONLY-TESTS is non-nil, restrict rule target completion
to test targets.  If ‘default-directory’ is not in a Bazel
package or repository, return an empty completion table.  This
function should always be fast and not access the filesystem, but
the returned completion table can access the filesystem."
  (declare (ftype (function (string t) t)))
  ;; We return a completion function so that we don’t have to find all targets
  ;; eagerly.  See Info node ‘(elisp) Programmed Completion’.
  (bazel--target-completion-table-with-metadata
   (when-let* ((dir default-directory))
     (lambda (string predicate action)
       (cl-check-type string string)
       (cl-check-type predicate (or function null))
       (when-let* ((root (bazel--repo-root dir)))
         (let ((package (and (bazel--package-dir-p dir)
                             (bazel--package-name dir root)))
               (case-fold-search completion-ignore-case)
               (search-spaces-regexp nil))
           ;; We dynamically generate and use a helper completion table based on
           ;; the provided prefix pattern.
           (complete-with-action
            action
            (bazel--target-completion-table-1 root package pattern only-tests
                                              string)
            string predicate)))))))

(defun bazel--target-completion-table-1 (root package pattern only-tests string)
  "Return a completion table completing STRING to a Bazel target or pattern.
ROOT is the repository root directory.  PACKAGE is the current package
name, or nil if we’re completing from a directory that’s not a Bazel
package.  If PATTERN is non-nil, complete target patterns and skip
files.  If ONLY-TESTS is non-nil, restrict rule target completion to
test targets.  This is a helper function for
‘bazel--target-completion-table’."
  (declare (ftype (function (string (or string null) t t string) t)))
  (cl-check-type root string)
  (cl-check-type package (or string null))
  (cl-check-type string string)
  (pcase string
    ;; The following patterns should cover all potential target patterns from
    ;; https://bazel.build/run/build#specifying-build-targets as well as their
    ;; prefixes.  We are a bit more lenient than necessary to avoid convoluted
    ;; regular expressions.
    (""
     ;; By default, offer targets and subpackages of the current package, as
     ;; well as “//” to anchor the pattern at the root of the current
     ;; repository, since these are the most common patterns.  Also offer “@” to
     ;; select external repositories.
     (completion-table-merge
      (when package
        (bazel--target-completion-table-2 root nil package pattern only-tests
                                          :colon))
      ;; Relative subpackages are only allowed in target patterns.
      (when (and package pattern)
        (bazel--target-package-completion-table root nil package pattern))
      '("//" "@")))
    ((rx bos (let prefix ?@) (* (not (any ":/"))) eos)
     ;; Completion for external repository names.  Don’t include the main
     ;; (empty) repository here.
     (bazel--completion-table-with-prefix prefix
       (bazel--target-repo-completion-table root)))
    ((rx bos (let prefix (* (not ?:)) "/...:"))
     ;; Combination of package wildcard and target wildcard.
     (when pattern
       (bazel--completion-table-with-prefix prefix
         '("all" "all-targets" "*"))))
    ((rx bos (let prefix (? ?@ (+ (not (any ":/"))))) ?/ eos)
     ;; A single slash, optionally preceded by a repository reference, can only
     ;; be completed to “//”.
     (bazel--completion-table-with-prefix prefix '("//")))
    ((rx bos (? ?@ (let repo (+ (not (any ":/"))))) "//" eos)
     ;; In the repository root, offer “:” to start completing rule targets, as
     ;; well as subpackages.
     (bazel--completion-table-with-prefix string
       (completion-table-merge
        '(":")
        (bazel--target-package-completion-table root repo "" pattern))))
    ((rx bos (let prefix (* (not ?:)) ?/) "..." eos)
     ;; A package wildcard may optionally be followed by a target wildcard.
     (when pattern
       (bazel--completion-table-with-prefix prefix '("..." "...:"))))
    ((rx bos (let prefix (* (not ?:)) ?/) (** 1 2 ?.) eos)
     ;; “/.” in a package name can only be completed to a package wildcard.
     (when pattern
       (bazel--completion-table-with-prefix prefix '("..."))))
    ((rx bos
         (? ?@ (let repo (+ (not (any ":/"))))) "//"
         (let package (+ (not ?:))) ?/
         eos)
     ;; A full package name followed by a slash must be followed by a package
     ;; name or wildcard.
     (bazel--completion-table-with-prefix string
       (bazel--target-package-completion-table root repo package pattern)))
    ((rx bos
         (let prefix
           (? ?@ (let repo (+ (not (any ":/"))))) "//"
           (let package (* (not ?:)))
           ?:)
         (* (not ?:))
         eos)
     ;; Absolute target label prefix, including the colon.  Must complete to a
     ;; target label.
     (bazel--completion-table-with-prefix prefix
       (bazel--target-completion-table-2 root repo package pattern
                                         only-tests nil)))
    ((rx bos
         (let prefix (? ?@ (let repo (+ (not (any ":/"))))) "//")
         (+ (not ?:))
         eos)
     ;; Absolute package prefix, without colon.  Must complete to a package
     ;; name.
     (bazel--completion-table-with-prefix prefix
       (bazel--target-package-completion-table root repo "" pattern)))
    ((rx bos (let prefix ?:) (* (not ?:)) eos)
     ;; Target pattern relative to the current package.  Bazel accepts this only
     ;; if the current directory is a package.
     (when package
       (bazel--completion-table-with-prefix prefix
         (bazel--target-completion-table-2 root nil package pattern
                                           only-tests nil))))
    ((rx bos (not (any "@:/")) (* (not ?:)) ?/ eos)
     ;; Subpackage or subdirectory of the current package followed by a slash.
     ;; Normally followed by another package name or wildcard, but can also be a
     ;; target name containing a slash.  The interpretation of this clause
     ;; differs between target patterns and labels in BUILD files.
     (when package
       (if pattern
           (bazel--target-package-completion-table root nil package pattern)
         (bazel--target-completion-table-2 root nil package pattern
                                           only-tests nil))))
    ((rx bos
         (let prefix (let subpackage (not (any "@:/")) (* (not ?:))) ?:)
         (* (not ?:))
         eos)
     ;; Target pattern in a subpackage of the current package.  Must be
     ;; followed by a target name or wildcard.
     (when (and package pattern)
       (bazel--completion-table-with-prefix prefix
         (bazel--target-completion-table-2 root nil
                                           (file-name-concat package subpackage)
                                           pattern only-tests nil))))
    ((rx bos (not (any "@:/")) (* (not ?:)) eos)
     ;; Something else, could be either a target or a subpackage of the current
     ;; package.  Prefer targets.
     (when package
       (completion-table-merge
        (bazel--target-completion-table-2 root nil package pattern only-tests
                                          :colon)
        (when pattern
          (bazel--target-package-completion-table root nil package
                                                  pattern)))))))

(defun bazel--target-repo-completion-table (root)
  "Return a target completion table for external repository names.
ROOT is the current repository root directory.  This is a helper function
for ‘bazel--target-completion-table’."
  (declare (ftype (function (string) t)))
  (cl-check-type root string)
  (lambda (string predicate action)
    (cl-check-type string string)
    (cl-check-type predicate (or null function))
    (let ((mapping (bazel--repo-mapping root))
          ;; Filter out empty (main) repository.
          (completion-regexp-list (cons (rx anychar) completion-regexp-list)))
      (pcase action
        ('nil
         (try-completion string mapping predicate))
        ('t
         (pcase (all-completions string mapping predicate)
           (`(,(and candidate (pred (string-equal string))))
            ;; A single exact match; offer root package as well.
            (list candidate (concat candidate "//")))
           (candidates candidates)))
        ('lambda
          ;; The target ‘@foo’ is a shorthand for ‘@foo//:foo’.  We don’t
          ;; check for the existence of the ‘foo’ target here.
          (and (not (string-empty-p string))
               (test-completion string mapping predicate)))
        (`(boundaries . ,suffix)
         `(boundaries 0 . ,(string-match-p (rx (any "/:")) suffix)))))))

(defun bazel--target-package-completion-table (root repo package pattern)
  "Return a completion table for package patterns.
ROOT is the current repository root, REPO is apparent name of the external
repository or nil for the current repository, and PACKAGE is
the current package.  If PATTERN is non-nil, complete target patterns
and include wildcards.  This is a helper function for
‘bazel--target-completion-table’."
  (declare (ftype (function (string (or string null) string t) t)))
  (cl-check-type root string)
  (cl-check-type repo (or string null))
  (cl-check-type package string)
  (cl-assert (not (and repo (string-empty-p repo))))
  (when-let* ((root (bazel--external-repo-root repo root))
              (dir (file-name-as-directory (expand-file-name package root))))
    (lambda (string predicate action)
      (let* ((slash (string-match-p (rx ?/ (* (not ?/)) eos) string))
             (parent (substring-no-properties string 0 (or slash 0)))
             (prefix (if slash (concat parent "/") ""))
             (parent-dir (file-name-as-directory (expand-file-name parent dir)))
             (table (when (file-accessible-directory-p parent-dir)
                      ;; Merge actual package names and the “...” wildcard.
                      (bazel--completion-table-with-prefix prefix
                        (completion-table-merge
                         (bazel--target-package-completion-table-1 parent-dir)
                         (and pattern '("..."))))))
             (predicate
              (if (string-empty-p package)
                  ;; Skip convenience symlinks in the repository root.
                  (lambda (candidate)
                    (and (not (string-prefix-p "bazel-" candidate))
                         (if predicate (funcall predicate candidate) t)))
                predicate)))
        (complete-with-action action table string predicate)))))

(defun bazel--target-package-completion-table-1 (directory)
  "Return a completion table for Bazel packages found in DIRECTORY.
This is a helper function for
‘bazel--target-package-completion-table’."
  (declare (ftype (function (string) t)))
  (cl-check-type directory string)
  (lambda (string predicate action)
    (cl-check-type string string)
    (cl-check-type predicate (or null function))
    (let ((completion-regexp-list
           ;; Restrict completions to valid package names.
           (cons (rx bos (+ (any "A-Z" "a-z" "0-9" ?_ ?- ?.)) eos)
                 completion-regexp-list)))
      (add-function :before-while (var predicate)
                    #'bazel--target-completion-dir-p)
      (ignore-error file-error
        ;; ‘file-name-completion’ and ‘file-name-all-completions’ always
        ;; return directories as directory names.  Since a directory name
        ;; isn’t a valid package name, and we don’t want to give the user the
        ;; impression that they can’t enter a colon, strip the trailing slash.
        (pcase action
          ('nil
           (when-let* ((res (file-name-completion string directory predicate)))
             (bazel--remove-slash res)))
          ('t
           (cl-loop for cand in (file-name-all-completions string directory)
                    when (funcall predicate cand)
                    collect (bazel--remove-slash cand)))
          ('lambda
            ;; We complete target patterns, not packages!  In particular, a
            ;; valid target pattern can’t end in a slash.
            (and (not (string-empty-p string))
                 (not (directory-name-p string))
                 (file-accessible-directory-p
                  (expand-file-name string directory))
                 (funcall predicate directory)))
          (`(boundaries . ,suffix)
           `(boundaries 0 . ,(string-match-p (rx (any "/:")) suffix))))))))

(defun bazel--target-completion-table-2
    (root repo package pattern only-tests colon)
  "Return a completion table for Bazel targets or target patterns.
ROOT is the current repository root, REPO is the apparent name of the
external repository or nil for the current repository, and
PACKAGE is the package name within the repository.  If PATTERN is
non-nil, complete target patterns, include target wildcards like “:all”,
and skip files.  If ONLY-TESTS is non-nil, restrict rule target
completion to test targets.  If COLON is non-nil, prefix the wildcards
with a colon.  This is a helper function for
‘bazel--target-completion-table’."
  (declare (ftype (function (string (or string null) string t t t) t)))
  (cl-check-type root string)
  (cl-check-type repo (or string null))
  (cl-check-type package string)
  (cl-assert (not (and repo (string-empty-p repo))))
  (when-let* ((external-root (bazel--external-repo-root repo root))
              (build-file (bazel--locate-build-file
                           (expand-file-name package external-root))))
    (let ((completion-regexp-list
           (cons (rx bos (+ (any "a-z" "A-Z" "0-9" ?-
                                 "!%@^_` \"#$&'()*+,;<=>?[]{|}~/."))
                     eos)
                 completion-regexp-list)))
      (completion-table-merge
       (completion-table-with-cache
        (lambda (prefix)
          (cl-check-type prefix string)
          (append
           (bazel--call-with-file-buffer build-file
             (lambda (existing)
               ;; ‘bazel--complete-targets’ only works in ‘bazel-mode’.
               (unless existing (bazel-build-mode))
               (bazel--complete-targets prefix only-tests)))
           (unless pattern
             ;; Include source files only if we’re not completing a target
             ;; pattern.  Building a source file makes no sense.
             (bazel--complete-files (file-name-directory build-file) prefix))))
        completion-ignore-case)
       ;; We only want to add the wildcards if this is indeed a package.  Do
       ;; this here so that we don’t have to check twice.
       (when pattern
         (if colon
             '(":all" ":all-targets" ":*")
           '("all" "all-targets" "*")))))))

(defun bazel--target-completion-dir-p (string)
  "Return whether STRING is a valid package name.
Assume that STRING comes from ‘file-name-completion’ or
‘file-name-all-completions’.  This is a helper function for
‘bazel--target-completion-table’."
  (declare (ftype (function (string) t)))
  (cl-check-type string string)
  ;; No thorough check here, since this is only used for completion.  Filename
  ;; completion always returns directory names for directories, so this
  ;; syntactic check suffices.  See the code for ‘completion-file-name-table’
  ;; for prior art.
  (and (directory-name-p string)
       (not (string-prefix-p "." string))))

(defun bazel--annotate (target)
  "Annotate Bazel TARGET for completion.
TARGET should be a completion candidate returned by
‘bazel--target-completion-table’.  Return a string specifying the target
kind of TARGET, or nil if TARGET is not a Bazel target or its kind can’t
be determined.  This function is meant to be used as completion
annotation function; see Info node ‘(elisp) Programmed Completion’."
  (declare (ftype (function (string) (or string null)))
           (side-effect-free t))
  (cl-check-type target string)
  ;; Note that ‘bazel--complete-targets’ and ‘bazel--complete-files’ add the
  ;; ‘bazel-target-kind’ property to the last component of the target label, so
  ;; we check the last instead of the first character.
  (let ((n (length target)))
    (unless (eql n 0)
      (when-let* ((kind (get-text-property (1- n) 'bazel-target-kind target)))
        (format " (%s)" kind)))))

;;;; Miscellaneous helper functions

(defun bazel--locate-workspace-file (directory)
  "Return the file name of the Bazel WORKSPACE file in DIRECTORY.
Return nil if DIRECTORY doesn’t contain a WORKSPACE file.
DIRECTORY can be a directory name or directory file name."
  (declare (ftype (function (string) (or string null))))
  (cl-check-type directory string)
  (bazel--locate-file "WORKSPACE" (list directory) '(".bazel" "")))

(defun bazel--locate-build-file (directory)
  "Return the file name of the Bazel BUILD file in DIRECTORY.
Return nil if DIRECTORY is not a Bazel package (i.e., doesn’t
contain a BUILD file).  Assume that DIRECTORY is within a Bazel
repository.  DIRECTORY can be a directory name or directory file
name."
  (declare (ftype (function (string) (or string null))))
  (cl-check-type directory string)
  (bazel--locate-file "BUILD" (list directory) '(".bazel" "")))

(defun bazel--parse-label (label)
  "Parse Bazel label LABEL.
If LABEL isn’t syntactically valid, return nil.  Otherwise, return an
object of type ‘bazel--label’.  See URL
‘https://bazel.build/concepts/labels#labels-lexical-specification’ for
the lexical syntax of labels.

This function rejects labels containing canonical repository names."
  (declare (ftype (function (string) (or null bazel--label))))
  (cl-check-type label string)
  (let ((case-fold-search nil)
        (search-spaces-regexp nil))
    ;; See https://bazel.build/concepts/labels#target-names,
    ;; https://bazel.build/concepts/labels#package-names, and
    ;; https://github.com/bazelbuild/bazel/blob/9.3.3/src/main/java/com/google/devtools/build/lib/cmdline/RepositoryName.java#L57-L58.
    ;; We don’t reject some invalid labels here, e.g. package names starting
    ;; with a slash, since they don’t interfere with the pattern matching, and
    ;; Bazel will reject them anyway.
    (rx-let ((target (seq (+ (any "a-z" "A-Z" "0-9" ?-
                                  "! \"#$%&'()*+,./;<=>?@[]^_`{|}~"
                                  nonascii))))
             (package-char (any "a-z" "A-Z" "0-9" ?-
                                "! \"#$%&'()*+,.;<=>?@[]^_`{|}~" ?/))
             (package (* package-char))
             (package-not-empty (+ package-char))
             (repo (seq (any "a-z" "A-Z" "0-9")
                        (* (any ?- ?. ?_ "a-z" "A-Z" "0-9")))))
      (pcase (substring-no-properties label)
        ((rx bos
             (or
              ;; @repo//package:target
              (seq ?@ (let repo repo)
                   "//" (let package package)
                   ?: (let target target))
              ;; @repo//package
              (seq ?@ (let repo repo) "//" (let package package))
              ;; @repo
              ;; This syntax isn’t documented in
              ;; https://bazel.build/concepts/labels, but follows from
              ;; https://github.com/bazel-contrib/buildtools/blob/v6.3.3/build/rewrite.go#L260-L261.
              (seq ?@ (let repo repo))
              ;; //package:target
              (seq "//" (let package package)
                   ?: (let target target))
              ;; //package
              ;; Note that here the package can’t be empty.
              (seq "//" (let package package-not-empty))
              ;; :target
              (seq ?: (let target target))
              ;; target
              (seq (let target target)))
             eos)
         (unless target (setq target (bazel--default-target repo package)))
         (bazel--make-label repo package target))))))

(defun bazel--default-target (repository package)
  "Return the default target name for REPOSITORY and PACKAGE.
For a package “foo/bar”, “bar” is the default target.  For a
repository “foo”, “foo” in the root package is the default target.
REPOSITORY can be nil to refer to the current repository."
  (declare (ftype (function ((or null string) string) string)))
  (cl-check-type repository (or null string))
  (cl-check-type package string)
  (cl-assert (not (and repository (string-empty-p repository))))
  (if (and (stringp repository) (string-empty-p package))
      repository
    (let ((case-fold-search nil)
          (search-spaces-regexp nil))
      (pcase-exhaustive package
        ((rx (or bos ?/) (let target (* (not ?/))) eos)
         target)))))

(defun bazel--canonical (label)
  "Return the canonical form of a label, as a string.
LABEL must be a ‘bazel--label’ object; its package must be non-nil.
Return either @REPOSITORY//PACKAGE:TARGET or //PACKAGE:TARGET."
  (declare (ftype (function (bazel--label) string))
           (side-effect-free t))
  (let ((repository (bazel--label-repository label))
        (package (bazel--label-package label))
        (target (bazel--label-target label)))
    (cl-check-type repository (or null string))
    (cl-check-type package string)
    (cl-check-type target string)
    (concat (and repository (concat "@" repository)) "//" package ":" target)))

(defun bazel--remove-slash (string)
  "Remove a final slash from STRING."
  (declare (ftype (function (string) string))
           (side-effect-free t))
  (cl-check-type string string)
  ;; Don’t call ‘directory-file-name’ because that tries to invoke filename
  ;; handlers.
  (let ((i (1- (length string))))
    (if (and (natnump i) (eql (aref string i) ?/))
        (substring-no-properties string 0 i)
      string)))

(defun bazel--string-at-point ()
  "Return the string literal at point, or nil if not inside a string literal."
  (declare (ftype (function () (or string null))))
  (let ((state (syntax-ppss)))
    (when (ppss-string-terminator state) ; in string
      (let ((start (1+ (ppss-comment-or-string-start state))))
        (save-excursion
          ;; Jump to the closing quotation mark.
          (parse-partial-sexp (point) (point-max) nil nil state 'syntax-table)
          (buffer-substring-no-properties start (1- (point))))))))

(defun bazel--find-target-name (bound)
  "Search for a target name from point to BOUND.
If a target name was found, return non-nil and set the match to
the match text.  The second match group matches the name."
  (declare (ftype (function (integer) t)))
  (cl-check-type bound natnum)
  (let ((case-fold-search nil)
        (search-spaces-regexp nil))
    (and (re-search-forward
          (rx symbol-start "name" (* blank) ?= (* blank)
              (group (any "\"'"))
              (group (+ (any "a-z" "A-Z" "0-9" ?-
                             "!%@^_` #$&()*+,;<=>?[]{|}~/.")))
              ;; Don’t look for dynamic target names such as "foo" + SUFFIX;
              ;; only fontifying the "foo" part would be confusing.
              (backref 1) (* blank) (any ",)"))
          bound t)
         (let ((syntax (syntax-ppss (match-beginning 0))))
           (and (> (ppss-depth syntax) 0)
                (null (ppss-comment-or-string-start syntax)))))))

(defun bazel--find-magic-comment (bound)
  "Search for a magic comment from point to BOUND.
If a magic comment was found, return non-nil and set the match to
the comment text."
  (declare (ftype (function (integer) t)))
  (cl-check-type bound natnum)
  ;; Buildifier's magic comment detection appears to be case-insensitive, but
  ;; isn't documented as such.  Reference in the source: https://git.io/JO6FG.
  (let ((case-fold-search t)
        (search-spaces-regexp nil))
    (with-case-table ascii-case-table
      (and (re-search-forward bazel--magic-comment-regexp bound t)
           (ppss-comment-depth (syntax-ppss))))))

(defun bazel--line-column-pos (line column)
  "Return buffer position in the current buffer for LINE and COLUMN.
Restrict LINE to the buffer size and COLUMN to the number of
characters in LINE.  COLUMN is measured in characters, not visual
columns."
  (declare (ftype (function (integer integer) integer)))
  (cl-check-type line natnum)
  (cl-check-type column natnum)
  (save-excursion
    (without-restriction
      (goto-char (point-min))
      (forward-line (1- line))
      (min (line-end-position) (+ (point) column)))))

(defun bazel--completion-table-with-prefix (prefix table)
  "Return a completion table based on TABLE with the given PREFIX.
The returned completion table completes strings of the form
\(concat PREFIX STRING), if TABLE completes STRING."
  (declare (ftype (function (string t) t))
           (indent 1))  ; reduces horizontal whitespace
  (cl-check-type prefix string)
  (if (string-empty-p prefix)
      table  ; small optimization
    (completion-table-subvert table prefix "")))

(defun bazel--target-completion-table-with-metadata (table)
  "Return a completion table based on TABLE with some Bazel-specific metadata.
TABLE should provide completion for Bazel targets or target patterns."
  (declare (ftype (function (t) t)))
  (bazel--completion-table-with-metadata
   table '((category . bazel-target)
           (annotation-function . bazel--annotate))))

(defun bazel--call-with-file-buffer (filename function)
  "Call FUNCTION in some buffer that contains the contents of FILENAME.
If there’s an existing buffer visiting FILENAME, use that and call
FUNCTION as (FUNCTION t).  Otherwise, create a new temporary buffer,
insert the contents of FILENAME there, and call FUNCTION
as (FUNCTION nil).  In any case, return the value that FUNCTION returns."
  (declare (ftype (function (string (function (boolean) t)) t))
           (indent 1))
  (cl-check-type filename string)
  (cl-check-type function function)
  (if-let* ((buffer (find-buffer-visiting filename)))
      (with-current-buffer buffer
        (funcall function t))
    (with-temp-buffer
      (insert-file-contents filename)
      (funcall function nil))))

(defun bazel--locate-file (filename path &optional suffixes)
  "Variant of ‘locate-file’ that returns quoted filenames.
See Info node ‘(elisp) Locating Files’ for a description of the
FILENAME, PATH, and SUFFIXES arguments.  Plain ‘locate-file’ doesn’t
return quoted filenames, see URL ‘https://bugs.gnu.org/80820’, but this
function does if the first directory in PATH is quoted."
  (declare (ftype (function (string cons &optional list) (or null string))))
  (cl-check-type filename string)
  (cl-check-type path cons)
  (cl-check-type suffixes list)
  (when-let* ((result (locate-file filename path suffixes)))
    (if (file-name-quoted-p (car path)) (file-name-quote result) result)))

;;;; Polyfills

(defalias 'bazel--json-parse-buffer
  (if (and (fboundp 'json-parse-buffer) (json-available-p))
      #'json-parse-buffer
    (lambda ()
      "Polyfill for ‘json-parse-buffer’."
      (let ((json-object-type 'hash-table)
            (json-array-type 'vector)
            (json-key-type 'string)
            (json-null :null)
            (json-false :false)
            (json-pre-element-read-function nil)
            (json-post-element-read-function nil))
        (json-read)))))

(defalias 'bazel--completion-table-with-metadata
  (if (fboundp 'completion-table-with-metadata)
      #'completion-table-with-metadata
    (lambda (table metadata)
      "Polyfill for ‘completion-table-with-metadata’."
      (cl-check-type metadata list)
      (lambda (string predicate action)
        (if (eq action 'metadata)
            `(metadata . ,metadata)
          (complete-with-action action table string predicate))))))

(provide 'bazel)
;;; bazel.el ends here
