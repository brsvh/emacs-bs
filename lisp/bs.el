;;; bs.el --- Personal Emacs Lisp extensions -*- lexical-binding: t; -*-

;; Copyright (C) 2022-2026 Bingshan Chang

;; Author: Bingshan Chang <chang@bingshan.org>
;; Keywords: extensions
;; Package-Requires: ((edit-indirect "0.1.13") (emacs "30.1")
;;                    (htmlize "1.58") (khalel "0.1.16")
;;                    (mu4e "1.14.2") (tabspaces "1.7"))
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

;; Personal Emacs Lisp extensions.

;;; Code:

(require 'bs-lib)
(require 'bs-ext)
(require 'bs-contacts)
(require 'bs-denote)
(require 'bs-edit-indirect)
(require 'bs-hooks)
(require 'bs-htmlize)
(require 'bs-khal)
(require 'bs-org-agenda)
(require 'bs-org-babel)
(require 'bs-picture)
(require 'bs-project)
(require 'bs-sort)

(provide 'bs)
;;; bs.el ends here
