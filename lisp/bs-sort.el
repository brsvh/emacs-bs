;;; bs-sort.el --- Line sorting helpers  -*- lexical-binding: t; -*-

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

;; Sort complete lines with per-operation Transient options, or use
;; `bs-sort-lines-natural' directly for natural/version ordering.

;;; Code:

(require 'sort)
(require 'transient)

(defvar bs-sort--active-markers nil
  "Markers currently held by an active `bs-sort-menu' invocation.")

(defun bs-sort--detach-markers ()
  "Detach all markers recorded in `bs-sort--active-markers'."
  (dolist (marker bs-sort--active-markers)
    (when (markerp marker)
      (set-marker marker nil)))
  (setq bs-sort--active-markers nil))

(defun bs-sort--cleanup-on-exit ()
  "Detach `bs-sort-menu' scope markers when the menu exits."
  (unless (or (and transient--prefix
                   (eq (oref transient--prefix command)
                       'bs-sort-menu))
              (assq 'bs-sort-menu transient--stack))
    (bs-sort--detach-markers)
    (remove-hook 'transient-exit-hook #'bs-sort--cleanup-on-exit)))

(defun bs-sort--check-complete-lines (begin end)
  "Signal `user-error' unless BEGIN through END spans complete lines."
  (let ((beg (min begin end))
        (end (max begin end)))
    (unless (and (save-excursion (goto-char beg) (bolp))
                 (save-excursion
                   (goto-char end) (or (bolp) (eobp))))
      (user-error "Select complete lines to sort"))))

(defun bs-sort--region (begin end natural ignore-case reverse)
  "Sort complete lines from BEGIN to END.
Use natural/version order when NATURAL is non-nil, otherwise lexical
order.  IGNORE-CASE folds case; REVERSE selects descending order."
  (let ((begin (min begin end))
        (end (max begin end))
        (inhibit-field-text-motion t))
    (bs-sort--check-complete-lines begin end)
    (save-excursion
      (save-restriction
        (narrow-to-region begin end)
        (goto-char (point-min))
        (sort-subr
         reverse #'forward-line #'end-of-line
         (lambda ()
           (let ((key (buffer-substring-no-properties
                       (point) (line-end-position))))
             (if ignore-case (downcase key) key)))
         nil
         (if natural #'string-version-lessp #'string-lessp))))))

(defun bs-sort--apply (natural)
  "Sort the menu's saved region, using natural order if NATURAL."
  (unless (and transient-current-prefix
               (eq (oref transient-current-prefix command)
                   'bs-sort-menu)
               (consp (oref transient-current-prefix scope)))
    (user-error "Invoke this command from `bs-sort-menu'"))
  (pcase-let* ((`(,begin . ,end)
                (oref transient-current-prefix scope))
               (buffer (and (markerp begin) (marker-buffer begin)))
               (args (transient-args 'bs-sort-menu)))
    (unwind-protect
        (progn
          (unless (and (buffer-live-p buffer)
                       (markerp end)
                       (eq (marker-buffer end) buffer))
            (user-error "The source buffer was closed"))
          (with-current-buffer buffer
            (barf-if-buffer-read-only)
            (bs-sort--region (marker-position begin)
                             (marker-position end)
                             natural
                             (member "--ignore-case" args)
                             (member "--reverse" args))))
      (when (markerp begin) (set-marker begin nil))
      (when (markerp end) (set-marker end nil)))))

(defun bs-sort--lexical ()
  "Sort the menu's saved region in lexical order."
  (interactive)
  (bs-sort--apply nil))

(defun bs-sort--natural ()
  "Sort the menu's saved region in natural/version order."
  (interactive)
  (bs-sort--apply t))

;;;###autoload
(defun bs-sort-lines-natural (begin end &optional reverse)
  "Sort complete lines from BEGIN to END in natural/version order.
A prefix argument or non-nil REVERSE selects descending order."
  (interactive "*r\nP")
  (bs-sort--region begin end t nil reverse))

;;;###autoload
(transient-define-prefix
 bs-sort-menu (begin end)
 "Choose sorting options for complete lines from BEGIN to END.
Options apply only to this invocation."
 :init-value (lambda (obj) (oset obj value nil))
 [["Options for this operation"
   ("-i" "Ignore case" "--ignore-case")
   ("-r" "Descending" "--reverse")]
  ["Sort selected lines"
   ("l" "Lexical" bs-sort--lexical)
   ("v" "Natural / version" bs-sort--natural)]]
 (interactive "*r")
 (bs-sort--check-complete-lines begin end)
 (bs-sort--detach-markers)
 (let ((beg-marker (copy-marker (min begin end)))
       (end-marker (copy-marker (max begin end) t)))
   (setq bs-sort--active-markers (list beg-marker end-marker))
   (add-hook 'transient-exit-hook #'bs-sort--cleanup-on-exit)
   (transient-setup 'bs-sort-menu nil nil
                    :scope (cons beg-marker end-marker))))

(provide 'bs-sort)
;;; bs-sort.el ends here
