;;; bs-org-babel.el --- Lazy Org Babel backend loader  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Bingshan Chang

;; Author: Bingshan Chang <chang@bingshan.org>
;; Keywords: outlines, languages
;; Version: 0.1.0

;; This file is not part of GNU Emacs.

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published
;; by the Free Software Foundation, either version 3 of the License,
;; or (at your option) any later version.

;; This file is distributed in the hope that it will be useful, but
;; WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
;; General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this file.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Enable `bs-org-babel-mode' to load configured Org Babel language
;; backends lazily on first block inspection, execution, expansion, or
;; session start, avoiding eager `ob-*' loading when opening Org
;; buffers.

;;; Code:

(require 'subr-x)

(declare-function org-element-context "org-element"
                  (&optional element))
(declare-function org-element-map "org-element"
                  (data types fun &optional info first-match
                        no-recursion with-affiliated no-undefer))
(declare-function org-element-property "org-element-ast"
                  (property node &optional dflt force-undefer))
(declare-function org-element-type "org-element-ast"
                  (node &optional anonymous))

(defvar org-babel-shell-names)

(defgroup bs-org-babel nil
  "Lazy loading of Org Babel language backends."
  :group 'org-babel
  :prefix "bs-org-babel-")

(defcustom bs-org-babel-languages '((emacs-lisp . t))
  "Alist of Org Babel languages to load lazily on first use.
Each entry is (LANGUAGE . TARGET), where LANGUAGE is a symbol or
string naming a source-block language, and TARGET is one of:
- t to load the default `ob-LANGUAGE' feature (or its canonical
  built-in feature for aliases such as `C++' and `bash');
- a feature symbol (such as `ob-ts-node') to load explicitly;
- nil to disable lazy loading for LANGUAGE."
  :type '(alist :key-type (choice symbol string)
                :value-type (choice (const :tag "Enabled" t)
                                    (const :tag "Disabled" nil)
                                    (symbol :tag "Feature")))
  :risky t
  :group 'bs-org-babel)

(defconst bs-org-babel--language-aliases
  '(("C++" . C)
    ("D" . C)
    ("cpp" . C)
    ("clojurescript" . clojure)
    ("elisp" . emacs-lisp)
    ("matlab" . octave))
  "Alist mapping Org Babel language aliases to canonical keys.")

(defconst bs-org-babel--default-shell-names
  '("ash" "bash" "csh" "dash" "fish" "ksh" "mksh" "posh" "sh" "zsh")
  "Default shell names handled by `ob-shell' before it is loaded.")

(defconst bs-org-babel--first-info-advised-functions
  '(org-babel-exp-results
    org-babel-sha1-hash
    org-babel-session-buffer)
  "Org Babel functions accepting INFO as their first argument.")

(defconst bs-org-babel--info-advised-functions
  '(org-babel-execute-src-block
    org-babel-expand-src-block
    org-babel-load-in-session
    org-babel-initiate-session)
  "Org Babel functions accepting INFO as their second argument.")

(defconst bs-org-babel--lint-advised-functions
  '(org-lint-suspicious-language-in-src-block
    org-lint-wrong-header-argument
    org-lint-wrong-header-value)
  "Org Lint checkers that inspect loaded Org Babel backends.")

(defun bs-org-babel--normalize-name (language)
  "Return LANGUAGE as a non-empty string, or nil."
  (let ((name (cond
               ((stringp language) language)
               ((and (symbolp language) (not (booleanp language)))
                (symbol-name language)))))
    (when (and name (not (string-empty-p name)))
      name)))

(defun bs-org-babel--lookup (name)
  "Return the matching (KEY . TARGET) entry for NAME, or nil."
  (let ((entries bs-org-babel-languages)
        (found nil))
    (while (and entries (not found))
      (let* ((entry (car entries))
             (key (and (consp entry)
                       (bs-org-babel--normalize-name (car entry)))))
        (when (and key (string= key name))
          (setq found entry)))
      (setq entries (cdr entries)))
    found))

(defun bs-org-babel--shell-names ()
  "Return active or Customize-saved `org-babel-shell-names'."
  (if (and (boundp 'org-babel-shell-names)
           (listp org-babel-shell-names))
      org-babel-shell-names
    (let ((saved (or (cdr-safe (car-safe (get 'org-babel-shell-names
                                              'theme-value)))
                     (get 'org-babel-shell-names 'saved-value))))
      (pcase saved
        (`((quote ,(and (pred listp) names)) . ,_) names)
        (`(nil . ,_) nil)
        (_ bs-org-babel--default-shell-names)))))

(defun bs-org-babel--canonical-language (name)
  "Return the canonical language symbol for alias NAME, or nil."
  (or (alist-get name bs-org-babel--language-aliases
                 nil nil #'string=)
      (and (member name (bs-org-babel--shell-names)) 'shell)))

(defun bs-org-babel--target-feature (name target)
  "Resolve TARGET for canonical or explicit language NAME."
  (cond
   ((null target) nil)
   ((eq target t)
    (let ((canon (bs-org-babel--canonical-language name)))
      (intern (concat "ob-" (if canon (symbol-name canon) name)))))
   ((symbolp target) target)
   (t nil)))

;;;###autoload
(defun bs-org-babel-resolve-feature (language)
  "Return the configured Org Babel feature symbol for LANGUAGE.
Return nil if LANGUAGE is disabled or not configured in
`bs-org-babel-languages'."
  (when-let* ((name (bs-org-babel--normalize-name language)))
    (if-let* ((exact (bs-org-babel--lookup name)))
        (bs-org-babel--target-feature name (cdr exact))
      (when-let* ((canon (bs-org-babel--canonical-language name))
                  (entry (bs-org-babel--lookup (symbol-name canon))))
        (bs-org-babel--target-feature (symbol-name canon)
                                      (cdr entry))))))

;;;###autoload
(defun bs-org-babel-load-language (language)
  "Ensure the configured Org Babel backend for LANGUAGE is loaded.
Return the loaded feature symbol, or nil if LANGUAGE is not enabled."
  (when-let* ((feature (bs-org-babel-resolve-feature language)))
    (unless (featurep feature)
      (save-match-data
        (require feature)))
    feature))

(defun bs-org-babel--before-get-src-block-info (&optional _no-eval
                                                          datum
                                                          &rest _)
  "Load the Babel backend for DATUM or the block at point."
  (when (bound-and-true-p bs-org-babel-mode)
    (save-match-data
      (when-let* ((el (or datum
                          (and (fboundp 'org-element-context)
                               (org-element-context))))
                  ((memq (org-element-type el)
                         '(inline-src-block src-block)))
                  (lang (org-element-property :language el)))
        (bs-org-babel-load-language lang)))))

(defun bs-org-babel--before-with-first-info (&optional info &rest _)
  "Load the Babel backend for precomputed source block INFO."
  (when (and (bound-and-true-p bs-org-babel-mode) (consp info))
    (bs-org-babel-load-language (car info))))

(defun bs-org-babel--before-with-info (&optional _arg info &rest _)
  "Load the Babel backend for precomputed source block INFO."
  (when (and (bound-and-true-p bs-org-babel-mode) (consp info))
    (bs-org-babel-load-language (car info))))

(defun bs-org-babel--before-with-lang (&optional lang &rest _)
  "Load the Babel backend for source block language LANG."
  (when (bound-and-true-p bs-org-babel-mode)
    (bs-org-babel-load-language lang)))

(defun bs-org-babel--load-header-args-lang (str)
  "Load the Babel backend named in a `header-args:LANG' STR."
  (let ((case-fold-search t))
    (when (and (stringp str)
               (string-match "\\`header-args:\\(\\S-+\\)" str))
      (let ((lang (match-string 1 str)))
        (or (bs-org-babel-load-language lang)
            (and (string-suffix-p "+" lang)
                 (bs-org-babel-load-language
                  (substring lang 0 -1))))))))

(defun bs-org-babel--before-org-lint (ast &rest _)
  "Load configured Babel backends referenced in Org AST."
  (when (and (bound-and-true-p bs-org-babel-mode)
             (fboundp 'org-element-map))
    (save-match-data
      (org-element-map
       ast
       '(inline-src-block keyword
                          node-property src-block)
       (lambda (datum)
         (pcase (org-element-type datum)
           ((or 'inline-src-block 'src-block)
            (bs-org-babel-load-language
             (org-element-property :language datum)))
           ('keyword
            (when (string= (org-element-property :key datum)
                           "PROPERTY")
              (bs-org-babel--load-header-args-lang
               (org-element-property :value datum))))
           ('node-property
            (bs-org-babel--load-header-args-lang
             (org-element-property :key datum)))))))))

;;;###autoload
(define-minor-mode bs-org-babel-mode
  "Lazily load configured Org Babel language backends on first use."
  :global t
  :group 'bs-org-babel
  (if bs-org-babel-mode
      (progn
        (advice-add 'org-babel-get-src-block-info :before
                    #'bs-org-babel--before-get-src-block-info)
        (advice-add 'org-babel-enter-header-arg-w-completion :before
                    #'bs-org-babel--before-with-lang)
        (dolist (fn bs-org-babel--first-info-advised-functions)
          (advice-add fn :before
                      #'bs-org-babel--before-with-first-info))
        (dolist (fn bs-org-babel--info-advised-functions)
          (advice-add fn :before #'bs-org-babel--before-with-info))
        (dolist (fn bs-org-babel--lint-advised-functions)
          (advice-add fn :before #'bs-org-babel--before-org-lint)))
    (advice-remove 'org-babel-get-src-block-info
                   #'bs-org-babel--before-get-src-block-info)
    (advice-remove 'org-babel-enter-header-arg-w-completion
                   #'bs-org-babel--before-with-lang)
    (dolist (fn bs-org-babel--first-info-advised-functions)
      (advice-remove fn #'bs-org-babel--before-with-first-info))
    (dolist (fn bs-org-babel--info-advised-functions)
      (advice-remove fn #'bs-org-babel--before-with-info))
    (dolist (fn bs-org-babel--lint-advised-functions)
      (advice-remove fn #'bs-org-babel--before-org-lint))))

(provide 'bs-org-babel)
;;; bs-org-babel.el ends here
