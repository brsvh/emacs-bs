;;; bs-denote.el --- Denote note helpers  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Bingshan Chang

;; Author: Bingshan Chang <chang@bingshan.org>
;; Keywords: extensions
;; Version: 0.1.0

;; This file is not part of GNU Emacs.

;; This file is free software: you can redistribute it and/or modify
;; it under the terms of the GNU Free Software Foundation, either
;; version 3 of the License, or (at your option) any later version.

;; This file is distributed in the hope that it will be useful, but
;; WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
;; General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this file.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; Interactive helpers for creating structured Denote reading notes
;; and associating existing Denote notes with Citar bibliography
;; entries.

;;; Code:

(declare-function citar-denote-add-reference "citar-denote"
                  (&optional nocite))
(declare-function denote "denote"
                  (&optional title keywords file-type subdirectory
                             date template signature))
(declare-function denote-title-prompt "denote"
                  (&optional default-title prompt-text))
(declare-function outline-next-heading "outline" ())

(defun bs-denote--create-reading-note (keyword template)
  "Create an Org reading note with KEYWORD and TEMPLATE.
Move point to the first outline heading in the new note buffer."
  (require 'denote)
  (denote (denote-title-prompt) (list keyword) 'org nil nil template)
  (goto-char (point-min))
  (outline-next-heading))

;;;###autoload
(defun bs-denote-add-reference ()
  "Associate the current Denote note with a bibliography entry.
Load `citar' before invoking `citar-denote-add-reference' so
configurations that enable `citar-denote' after `citar' do not
recurse."
  (interactive)
  (require 'citar)
  (require 'citar-denote)
  (call-interactively #'citar-denote-add-reference))

;;;###autoload
(defun bs-denote-book ()
  "Create an Org book note using the `book' keyword and template."
  (interactive)
  (bs-denote--create-reading-note "book" 'book))

;;;###autoload
(defun bs-denote-paper ()
  "Create an Org paper note using the `paper' keyword and template."
  (interactive)
  (bs-denote--create-reading-note "paper" 'paper))

(provide 'bs-denote)
;;; bs-denote.el ends here
