;;; bs-edit-indirect.el --- Indirect editing helpers  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Bingshan Chang

;; Author: Bingshan Chang <chang@bingshan.org>
;; Keywords: extensions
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

;; This package provides helpers for editing embedded source regions
;; in separate buffers.

;;; Code:

(require 'cl-lib)
(require 'edit-indirect)
(require 'subr-x)
(require 'treesit)

(declare-function markdown-ts--code-block-language-mode
                  "markdown-ts-mode" (lang))
(declare-function markdown-edit-code-block "markdown-mode" ())

(defvar markdown-ts-default-code-block-mode)

(defun bs-edit-indirect--markdown-ts-code-block ()
  "Edit the Tree-sitter Markdown fenced code block at point."
  (unless (treesit-ready-p 'markdown t)
    (user-error "Tree-sitter Markdown parser is unavailable"))
  (let* ((root (treesit-buffer-root-node 'markdown))
         (capture
          (car (last (treesit-query-capture
                      root '((fenced_code_block) @block)
                      (point) (min (1+ (point)) (point-max))))))
         (block (cdr capture)))
    (unless block
      (user-error "Point is not in a fenced Markdown code block"))
    (let* ((block-start (treesit-node-start block))
           (block-end (treesit-node-end block)))
      (when (or (< block-start (point-min))
                (> block-end (point-max)))
        (user-error
         "Markdown code block extends outside narrowed region"))
      (let* ((last-child (treesit-node-child block -1 'named))
             (beg (save-excursion
                    (goto-char block-start)
                    (forward-line 1)
                    (min (point) block-end)))
             (end (if (and last-child
                           (equal (treesit-node-type last-child)
                                  "fenced_code_block_delimiter")
                           (>= (treesit-node-start last-child) beg))
                      (save-excursion
                        (goto-char (treesit-node-start last-child))
                        (max beg (line-beginning-position)))
                    block-end))
             (language-node
              (treesit-search-subtree block "\\`language\\'"))
             (language-text
              (and language-node
                   (string-trim (treesit-node-text language-node t))))
             (mode
              (or (and language-text
                       (not (string-empty-p language-text))
                       (markdown-ts--code-block-language-mode
                        (intern language-text)))
                  (and (boundp 'markdown-ts-default-code-block-mode)
                       markdown-ts-default-code-block-mode)
                  #'fundamental-mode))
             (edit-indirect-guess-mode-function
              (lambda (_parent-buffer _beg _end)
                (funcall mode))))
        (edit-indirect-region beg end t)))))

;;;###autoload
(defun bs-edit-indirect-markdown-code-block ()
  "Edit the fenced Markdown code block at point indirectly."
  (interactive)
  (cond
   ((derived-mode-p 'markdown-ts-mode)
    (bs-edit-indirect--markdown-ts-code-block))
   ((derived-mode-p 'markdown-mode)
    (markdown-edit-code-block))
   (t
    (user-error "Current buffer is not in a Markdown mode"))))

(defun bs-edit-indirect--nix-literal-string-content-bounds (bounds)
  "Return content BOUNDS without delimiter-only lines."
  (let ((beg (car bounds))
        (end (cdr bounds)))
    (when (and (< beg end)
               (eq (char-after beg) ?\n))
      (setq beg (1+ beg)))
    (save-excursion
      (goto-char end)
      (let ((line-beg (line-beginning-position)))
        (when (and (< beg end)
                   (> line-beg (point-min))
                   (eq (char-before line-beg) ?\n)
                   (string-match-p
                    "\\`[ \t]*\\'"
                    (buffer-substring-no-properties line-beg end)))
          (setq end (max beg (1- line-beg))))))
    (cons beg end)))

(defun bs-edit-indirect--nix-mode-literal-string-bounds ()
  "Return inner (BEG . END) bounds of the Nix literal string at point.
Scan Nix lexical structure directly within the accessible buffer so
nested interpolations, escapes, and comments are handled accurately."
  (let ((case-fold-search nil)
        (target (point))
        (stack nil)
        (best nil))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (pcase (car stack)
          (`(indented . ,start)
           (if (re-search-forward "''\\|\\$\\$\\|\\${" nil 'move)
               (pcase (match-string 0)
                 ("${" (push 'interp stack))
                 ("$$" nil)
                 ("''"
                  (let ((after (point)))
                    (cond
                     ((eq (char-after after) ?')
                      (forward-char 1))
                     ((eq (char-after after) ?$)
                      (forward-char 1))
                     ((eq (char-after after) ?\\)
                      (forward-char
                       (if (< (1+ after) (point-max)) 2 1)))
                     (t
                      (pop stack)
                      (when (and (<= start target)
                                 (< target after)
                                 (or (null best)
                                     (> start (car best))))
                        (setq best (cons start after))))))))
             (goto-char (point-max))))
          ('dquote
           (if (re-search-forward
                "\\\\\\(?:.\\|\n\\)\\|\"\\|\\$\\$\\|\\${" nil 'move)
               (pcase (match-string 0)
                 ("\"" (pop stack))
                 ("${" (push 'interp stack)))
             (goto-char (point-max))))
          (_
           (if (re-search-forward
                (concat "[a-zA-Z_][a-zA-Z0-9_'-]*\\|"
                        "#\\|/\\*\\|''\\|\"\\|{\\|}")
                nil 'move)
               (pcase (match-string 0)
                 ("#" (forward-line 1))
                 ("/*"
                  (unless (search-forward "*/" nil 'move)
                    (goto-char (point-max))))
                 ("''"
                  (push (cons 'indented (match-beginning 0)) stack))
                 ("\""
                  (push 'dquote stack))
                 ("{"
                  (push 'brace stack))
                 ("}"
                  (when (memq (car stack) '(brace interp))
                    (pop stack))))
             (goto-char (point-max)))))))
    (cond
     (best
      (cons (+ (car best) 2) (- (cdr best) 2)))
     ((cl-some (lambda (frame)
                 (and (consp frame)
                      (eq (car frame) 'indented)
                      (<= (cdr frame) target)))
               stack)
      (user-error "Nix literal string is not closed"))
     (t nil))))

;;;###autoload
(defun bs-edit-indirect-nix-literal-string ()
  "Edit the Nix literal string at point indirectly."
  (interactive)
  (let ((bounds
         (if (derived-mode-p 'nix-ts-mode)
             (progn
               (unless (treesit-ready-p 'nix t)
                 (user-error "Tree-sitter Nix parser is unavailable"))
               (when-let*
                   ((capture
                     (car (last (treesit-query-capture
                                 (treesit-buffer-root-node 'nix)
                                 '((indented_string_expression)
                                   @string)
                                 (point)
                                 (min (1+ (point)) (point-max))))))
                    (node (cdr capture))
                    (start (treesit-node-start node))
                    (end (treesit-node-end node)))
                 (when (or (< start (point-min))
                           (> end (point-max)))
                   (user-error
                    "Nix literal string extends past narrowing"))
                 (let ((open (treesit-node-child node 0))
                       (close (treesit-node-child node -1)))
                   (unless (and open
                                close
                                (not (treesit-node-eq open close))
                                (string= (treesit-node-type open)
                                         "''")
                                (string= (treesit-node-type close)
                                         "''")
                                (not (treesit-node-check
                                      open 'missing))
                                (not (treesit-node-check
                                      close 'missing))
                                (<= (treesit-node-end open)
                                    (treesit-node-start close)))
                     (user-error "Nix literal string is not closed"))
                   (cons (treesit-node-end open)
                         (treesit-node-start close)))))
           (bs-edit-indirect--nix-mode-literal-string-bounds))))
    (unless bounds
      (user-error "Point is not in a Nix literal string"))
    (setq bounds
          (bs-edit-indirect--nix-literal-string-content-bounds
           bounds))
    (let ((edit-indirect-guess-mode-function
           (lambda (_parent-buffer _beg _end)
             (fundamental-mode))))
      (edit-indirect-region (car bounds) (cdr bounds) t))))

(provide 'bs-edit-indirect)
;;; bs-edit-indirect.el ends here
