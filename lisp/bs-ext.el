;;; bs-ext.el --- Personal Extension -*- lexical-binding: t; -*-

;; Copyright (C) 2022-2026 Bingshan Chang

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

;; This is extension that provide additional features to support my
;; personal Emacs configuration.

;;; Code:

(require 'bs-lib)
(require 'simple)

(declare-function server-running-p "server" (&optional name))
(declare-function server-start "server"
                  (&optional leave-dead inhibit-prompt))
(declare-function untabify "tabify" (start end &optional arg))

(defgroup bs nil
  "Customize Bingshan Emacs extension."
  :prefix "bs-"
  :group 'emacs)

(defcustom bs-cache-directory (bs-path (bs-getenv "XDG_CACHE_HOME"
                                                  "~/.cache")
                                       "emacs/")
  "Directory beneath which additional volatile files are placed."
  :type 'directory
  :group 'bs)

(defcustom bs-config-directory (bs-path (bs-getenv "XDG_CONFIG_HOME"
                                                   "~/.config")
                                        "emacs/")
  "Directory beneath which additional config files are placed."
  :type 'directory
  :group 'bs)

(defcustom bs-data-directory (bs-path (bs-getenv "XDG_DATA_HOME"
                                                 "~/.local/share")
                                      "emacs/")
  "Directory beneath which additional non-volatile files are placed."
  :type 'directory
  :group 'bs)

(defcustom bs-state-directory (bs-path (bs-getenv "XDG_STATE_HOME"
                                                  "~/.local/state")
                                       "emacs/")
  "Directory beneath which additional state files are placed."
  :type 'directory
  :group 'bs)

(defun bs-ext--unloaded-autoload-p (obj)
  "Return non-nil if OBJ is a symbol with an unloaded autoload."
  (and (symbolp obj) (autoloadp (indirect-function obj))))

(defun bs-ext--resolve-keymap (obj)
  "Return the keymap list represented by OBJ, or signal an error."
  (let ((map (if (symbolp obj) (indirect-function obj) obj)))
    (unless (and (consp map) (keymapp map))
      (signal 'wrong-type-argument (list 'keymapp obj)))
    map))

(defun bs-ext--lookup-direct (keymap key)
  "Look up KEY directly in KEYMAP, ignoring KEYMAP's parent."
  (let ((parent (keymap-parent keymap)))
    (if (not parent)
        (lookup-key keymap key)
      (unwind-protect
          (progn
            (set-keymap-parent keymap nil)
            (lookup-key keymap key))
        (set-keymap-parent keymap parent)))))

(defun bs-ext--collect-keymap-entries (from)
  "Return bindings of FROM from lowest to highest precedence.
Shadowed ancestor bindings are omitted, and ancestor character ranges
are split around higher-precedence keys so they cannot clobber
existing subkeymaps in the destination."
  (let* ((seen (make-hash-table :test #'eq))
         (seen-ranges nil)
         (entries nil)
         (record-event
          (lambda (event binding is-map)
            (unless (and (integerp event)
                         (catch 'covered
                           (dolist (range seen-ranges)
                             (when (<= (car range) event (cdr range))
                               (throw 'covered t)))))
              (let ((status (gethash event seen)))
                (unless (eq status 'done)
                  (cond
                   (is-map
                    (puthash event 'keymap seen)
                    (push (cons event binding) entries))
                   ((eq status 'keymap)
                    (puthash event 'done seen))
                   (t
                    (puthash event 'done seen)
                    (push (cons event binding) entries)))))))))
    (map-keymap
     (lambda (event binding)
       (when event
         (let ((is-map
                (and (keymapp binding)
                     (not (bs-ext--unloaded-autoload-p binding)))))
           (cond
            ((not (consp event))
             (funcall record-event event binding is-map))
            (is-map
             (let ((k (car event))
                   (hi (cdr event)))
               (while (<= k hi)
                 (funcall record-event k binding t)
                 (setq k (1+ k)))))
            (t
             (let ((lo (car event))
                   (hi (cdr event))
                   (cuts nil))
               (maphash
                (lambda (k _status)
                  (when (and (integerp k) (<= lo k hi))
                    (push k cuts)))
                seen)
               (setq cuts (sort cuts #'<))
               (let ((start lo))
                 (dolist (k cuts)
                   (when (eq (gethash k seen) 'keymap)
                     (puthash k 'done seen))
                   (when (< start k)
                     (push (cons (if (= start (1- k))
                                     start
                                   (cons start (1- k)))
                                 binding)
                           entries))
                   (setq start (1+ k)))
                 (when (<= start hi)
                   (push (cons (if (= start hi)
                                   start
                                 (cons start hi))
                               binding)
                         entries)))
               (push (cons lo hi) seen-ranges)))))))
     from)
    entries))

(defun bs-ext--copy-keymap-into
    (from to visited &optional protected record-p)
  "Recursively copy bindings from keymap FROM into TO.
VISITED tracks already-entered source keymaps to guard against
cycles.  When PROTECTED is a hash table, destination subkeymaps
present in it are cloned instead of mutated in place; when
RECORD-P is non-nil, FROM and its parent chain are recorded in
PROTECTED."
  (unless (or (eq from to) (memq from visited))
    (when (and protected record-p)
      (let ((m from))
        (while (and m (not (gethash m protected)))
          (puthash m t protected)
          (setq m (keymap-parent m)))))
    (let ((visited (cons from visited))
          (entries (bs-ext--collect-keymap-entries from)))
      (dolist (entry entries)
        (let* ((event (car entry))
               (binding (cdr entry))
               (key (vector event)))
          (if (and (keymapp binding)
                   (not (bs-ext--unloaded-autoload-p binding)))
              (let* ((sub-from (bs-ext--resolve-keymap binding))
                     (sub-to (bs-ext--lookup-direct to key)))
                (when (or (not (keymapp sub-to))
                          (symbolp sub-to)
                          (eq sub-to sub-from)
                          (memq sub-to visited)
                          (and protected (gethash sub-to protected)))
                  (setq sub-to
                        (if (and (keymapp sub-to)
                                 (not (bs-ext--unloaded-autoload-p
                                       sub-to)))
                            (copy-keymap
                             (bs-ext--resolve-keymap sub-to))
                          (make-sparse-keymap)))
                  (define-key to key sub-to))
                (bs-ext--copy-keymap-into
                 sub-from sub-to visited protected record-p))
            (define-key to key binding)))))))

;;;###autoload
(defun bs-copy-keymap-recursively (from to)
  "Copy all bindings in keymap FROM into keymap TO recursively.
Return TO.  Bindings inherited by FROM are copied in precedence
order so direct bindings win over parent bindings, and subkeymaps
are merged into independent copies in TO without mutating FROM or
TO's parent keymaps."
  (let ((from-map (bs-ext--resolve-keymap from))
        (to-map (bs-ext--resolve-keymap to)))
    (unless (eq from-map to-map)
      (let ((snapshot (make-sparse-keymap))
            (source-maps (make-hash-table :test #'eq)))
        (bs-ext--copy-keymap-into from-map snapshot nil source-maps t)
        (bs-ext--copy-keymap-into
         snapshot to-map nil source-maps nil))))
  to)

;;;###autoload
(defun bs/delete-trailing-whitespace (&optional buffer)
  "Delete trailing whitespaces in BUFFER."
  (interactive "bBuffer: ")
  (with-current-buffer (or buffer (current-buffer))
    (delete-trailing-whitespace (point-min) (point-max))))

;;;###autoload
(defun bs/guess-buffer-major-mode (&optional buffer)
  "Guess the major mode of a BUFFER."
  (interactive "bBuffer: ")
  (with-current-buffer (or buffer (current-buffer))
    (and (set-auto-mode)
         (not (eq major-mode 'fundamental-mode)))))

;;;###autoload
(defun bs/guess-file-major-mode (&optional buffer)
  "Guess the major mode of a BUFFER.

The BUFFER must be saved in a file."
  (interactive "bBuffer: ")
  (with-current-buffer (or buffer (current-buffer))
    (and (buffer-file-name)
         (eq major-mode 'fundamental-mode)
         (bs/guess-buffer-major-mode (current-buffer)))))

;;;###autoload
(defun bs/server-start ()
  "Allow this Emacs process to be a server for client processes."
  (interactive)
  (require 'server)
  (unless (server-running-p)
    (server-start)))

;;;###autoload
(defun bs/untabify (&optional buffer)
  "Do `untabify' in BUFFER."
  (interactive "bBuffer: ")
  (with-current-buffer (or buffer (current-buffer))
    (untabify (point-min) (point-max))))

;;;###autoload
(progn
  (defvar ctl-c-4-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c 4'.")

  (defvar ctl-c-5-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c 5'.")

  (defvar ctl-c-a-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c a'.")

  (defvar ctl-c-c-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c c'.")

  (defvar ctl-c-f-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c f'.")

  (defvar ctl-c-home-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c <home>'.")

  (defvar ctl-c-m-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c m'.")

  (defvar ctl-c-n-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c n'.")

  (defvar ctl-c-p-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c p'.")

  (defvar ctl-c-r-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c r'.")

  (defvar ctl-c-s-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c s'.")

  (defvar ctl-c-t-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c t'.")

  (defvar ctl-c-v-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c v'.")

  (defvar ctl-c-w-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c w'.")

  (defvar ctl-c-x-map (make-sparse-keymap)
    "Keymap for sub-commands of \\`C-c x'.")

  (defvar ctl-c-map (make-sparse-keymap)
    "Default Keymap for \\`C-c' commands.")

  ;; Establish a structured `C-c' prefix hierarchy to group related
  ;; commands under stable, mnemonic sub-maps. This keeps custom key
  ;; bindings discoverable, avoids collisions, and scales as new
  ;; command groups are added over time.
  (keymap-set global-map "C-c"    ctl-c-map)
  (keymap-set ctl-c-map  "4"      ctl-c-4-map)
  (keymap-set ctl-c-map  "5"      ctl-c-5-map)
  (keymap-set ctl-c-map  "a"      ctl-c-a-map)
  (keymap-set ctl-c-map  "c"      ctl-c-c-map)
  (keymap-set ctl-c-map  "f"      ctl-c-f-map)
  (keymap-set ctl-c-map  "m"      ctl-c-m-map)
  (keymap-set ctl-c-map  "n"      ctl-c-n-map)
  (keymap-set ctl-c-map  "p"      ctl-c-p-map)
  (keymap-set ctl-c-map  "r"      ctl-c-r-map)
  (keymap-set ctl-c-map  "s"      ctl-c-s-map)
  (keymap-set ctl-c-map  "t"      ctl-c-t-map)
  (keymap-set ctl-c-map  "v"      ctl-c-v-map)
  (keymap-set ctl-c-map  "w"      ctl-c-w-map)
  (keymap-set ctl-c-map  "x"      ctl-c-x-map)
  (keymap-set ctl-c-map  "<home>" ctl-c-home-map))

(provide 'bs-ext)
;;; bs-ext.el ends here
