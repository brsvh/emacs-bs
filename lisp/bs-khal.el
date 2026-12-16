;;; bs-khal.el --- khal integration  -*- lexical-binding: t; -*-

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

;; This package integrates Khalel with the personal calendar
;; workflow.  Calendar imports run in a separate Emacs process so
;; that querying khal and rewriting the generated Org file do not
;; block the interactive Emacs session.

;;; Code:

(require 'bs-ext)
(require 'cl-lib)
(require 'khalel)
(require 'org-capture)
(require 'subr-x)

(declare-function calfw-refresh-calendar-buffer "calfw"
                  (&optional no-resize))
(declare-function org-agenda-redo "org-agenda" (&optional all))

(defgroup bs-khal nil
  "Personal khal and Khalel integration."
  :group 'calendar)

(defcustom bs-khal-default-calendar nil
  "Default writable calendar derived from the account configuration."
  :type '(choice (const :tag "Use Khalel default" nil)
                 string)
  :group 'bs-khal)

(defcustom bs-khal-calendar-directories nil
  "Directories containing calendar files read by khal."
  :type '(repeat directory)
  :group 'bs-khal)

(defcustom bs-khal-import-buffer-name "*bs-khal-import*"
  "Name of the buffer used by the background import process."
  :type 'string
  :group 'bs-khal)

(defcustom bs-khal-import-check-interval nil
  "Seconds between checks for calendar source changes.

When nil or non-positive, do not check periodically.  A check is
inexpensive and starts a full background import only when a calendar
file changed or the local date advanced."
  :type '(choice (const :tag "Do not check periodically" nil)
                 number)
  :group 'bs-khal)

(defcustom bs-khal-import-state-file
  (bs-path bs-state-directory "bs-khal-import-state")
  "File in which to persist the last successful import state."
  :type 'file
  :group 'bs-khal)

(defvar bs-khal--import-process nil
  "Current background calendar import process.")

(defvar bs-khal--import-pending nil
  "Whether another import should run after the current one.")

(defvar bs-khal--import-source-state nil
  "Calendar source state captured for the current import.")

(defvar bs-khal--last-import-state nil
  "Calendar source state captured for the last successful import.")

(defvar bs-khal--import-check-timer nil
  "Timer used to check whether calendar sources changed.")

(defun bs-khal--emacs-program ()
  "Return the Emacs executable used for background imports."
  (expand-file-name invocation-name invocation-directory))

(defun bs-khal--worker-import ()
  "Import into a temporary file and publish only after khal succeeds.
This function runs in the background Emacs process.  Signal an error
when khal fails, even if Khalel would only print a warning."
  (let* ((target (file-truename
                  (expand-file-name khalel-import-org-file)))
         (target-directory (file-name-directory target))
         (temporary-file
          (progn
            (make-directory target-directory t)
            (make-temp-file
             (expand-file-name ".bs-khal-" target-directory)
             nil ".org")))
         (program (or khalel-khal-command (executable-find "khal")))
         (original-call-process (symbol-function 'call-process))
         checked
         error-files)
    (unwind-protect
        (progn
          (let ((khalel-import-org-file temporary-file)
                (khalel-import-org-file-confirm-overwrite nil)
                (current-prefix-arg nil)
                (make-backup-files nil))
            (cl-letf
                (((symbol-function 'call-process)
                  (lambda (command &optional infile destination
                                   display &rest arguments)
                    (let ((stderr-file (and (listp destination)
                                            (cadr destination)))
                          status)
                      (when (and (equal command program)
                                 (stringp stderr-file))
                        (push stderr-file error-files))
                      ;; Khalel can pass config as a list pair.
                      (setq status
                            (apply original-call-process command
                                   infile destination display
                                   (if (equal command program)
                                       (flatten-tree arguments)
                                     arguments)))
                      (when (equal command program)
                        (setq checked t)
                        (unless (and (integerp status) (zerop status))
                          (error "Khal import failed (status %s): %s"
                                 status
                                 (if (and (stringp stderr-file)
                                          (file-readable-p
                                           stderr-file))
                                     (with-temp-buffer
                                       (insert-file-contents
                                        stderr-file)
                                       (string-trim (buffer-string)))
                                   "no diagnostic output"))))
                      status))))
              (khalel-import-events)))
          (unless checked
            (error "Khalel did not run the configured khal command"))
          (when-let* ((modes (file-modes target)))
            (set-file-modes temporary-file modes))
          (rename-file temporary-file target t))
      (when-let* ((buffer (find-buffer-visiting temporary-file)))
        (with-current-buffer buffer
          (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (dolist (file (cons temporary-file error-files))
        (when (file-exists-p file)
          (delete-file file))))))

(defun bs-khal--worker-form ()
  "Return the form evaluated by the background Emacs process."
  `(progn
     (require 'bs-khal)
     (setq khalel-import-end-date ',khalel-import-end-date
           khalel-import-format ',khalel-import-format
           khalel-import-org-file ',khalel-import-org-file
           khalel-import-org-file-confirm-overwrite nil
           khalel-import-org-file-header
           ',khalel-import-org-file-header
           khalel-import-org-file-read-only
           ',khalel-import-org-file-read-only
           khalel-import-start-date ',khalel-import-start-date
           khalel-khal-command ',khalel-khal-command
           khalel-khal-config ',khalel-khal-config)
     (bs-khal--worker-import)))

(defun bs-khal--worker-command ()
  "Return the command used for the background import process."
  (let ((library (or (locate-library "khalel")
                     (error "Cannot locate the Khalel library")))
        (worker-library
         (or (locate-library "bs-khal")
             (error "Cannot locate the calendar worker")))
        (print-length nil)
        (print-level nil))
    (list (bs-khal--emacs-program)
          "--batch"
          "--no-init-file"
          "--directory"
          (file-name-directory library)
          "--directory"
          (file-name-directory worker-library)
          "--eval"
          (prin1-to-string (bs-khal--worker-form)))))

(defun bs-khal--source-state ()
  "Return a digest of the calendar sources and local date."
  (let ((case-fold-search t)
        (print-length nil)
        (print-level nil)
        files)
    (dolist (directory bs-khal-calendar-directories)
      (let ((expanded (expand-file-name directory)))
        (when (file-directory-p expanded)
          (setq files
                (nconc files
                       (ignore-errors
                         (directory-files-recursively
                          expanded "\\.ics\\'")))))))
    (secure-hash
     'sha256
     (prin1-to-string
      (list
       2
       (format-time-string "%Y-%m-%d")
       (list khalel-import-start-date khalel-import-end-date
             khalel-import-format khalel-import-org-file
             khalel-import-org-file-header
             khalel-import-org-file-read-only
             khalel-khal-command khalel-khal-config)
       (delq
        nil
        (mapcar
         (lambda (file)
           (when-let* ((attributes
                        (ignore-errors (file-attributes file))))
             (list file
                   (file-attribute-size attributes)
                   (file-attribute-modification-time attributes))))
         (delete-dups (sort files #'string-lessp)))))))))

(defun bs-khal--read-import-state ()
  "Return the persisted state of the last successful import."
  (when (file-readable-p bs-khal-import-state-file)
    (condition-case nil
        (with-temp-buffer
          (insert-file-contents bs-khal-import-state-file)
          (read (current-buffer)))
      (error nil))))

(defun bs-khal--write-import-state (state)
  "Persist successful import STATE."
  (when-let* ((dir (file-name-directory
                    (expand-file-name bs-khal-import-state-file))))
    (make-directory dir t))
  (let ((print-length nil)
        (print-level nil))
    (with-temp-file bs-khal-import-state-file
      (prin1 state (current-buffer)))))

(defun bs-khal--refresh-buffers ()
  "Refresh buffers that display the imported calendar data."
  (when-let* ((file (and (stringp khalel-import-org-file)
                         khalel-import-org-file))
              (buffer (find-buffer-visiting file)))
    (with-current-buffer buffer
      (revert-buffer :ignore-auto :noconfirm)))
  (dolist (buffer (buffer-list))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (cond
         ((derived-mode-p 'org-agenda-mode)
          (with-demoted-errors "Could not refresh Org Agenda: %S"
            (let ((current-prefix-arg nil))
              (org-agenda-redo))))
         ((derived-mode-p 'calfw-calendar-mode)
          (with-demoted-errors "Could not refresh calfw: %S"
            (if-let* ((window (get-buffer-window buffer t)))
                (with-selected-window window
                  (calfw-refresh-calendar-buffer))
              (calfw-refresh-calendar-buffer t)))))))))

(defun bs-khal--import-sentinel (process _event)
  "Handle completion of background import PROCESS."
  (when (memq (process-status process) '(exit signal))
    (let* ((buffer (process-buffer process))
           (current (eq process bs-khal--import-process))
           (pending (and current bs-khal--import-pending))
           (source-state (and current bs-khal--import-source-state))
           (success (and (eq (process-status process) 'exit)
                         (zerop (process-exit-status process)))))
      (when current
        (setq bs-khal--import-pending nil
              bs-khal--import-process nil
              bs-khal--import-source-state nil))
      (if success
          (progn
            (when source-state
              (setq bs-khal--last-import-state source-state)
              (with-demoted-errors
                  "Could not persist calendar state: %S"
                (bs-khal--write-import-state source-state)))
            (when (and current
                       (buffer-live-p buffer)
                       (not (process-live-p
                             (get-buffer-process buffer))))
              (kill-buffer buffer))
            (with-demoted-errors
                "Could not refresh calendar buffers: %S"
              (bs-khal--refresh-buffers))
            (message "Calendar import finished")
            (when pending
              (bs-khal-import-events)))
        (let ((failure-detail
               (when (and pending (buffer-live-p buffer))
                 (with-current-buffer buffer
                   (let ((text (string-trim (buffer-string))))
                     (unless (string-empty-p text)
                       text))))))
          (display-warning
           'bs-khal
           (if failure-detail
               (format (concat "Calendar import failed with status %d"
                               " (%s); starting queued import")
                       (process-exit-status process)
                       failure-detail)
             (format "Calendar import failed with status %d; see %s"
                     (process-exit-status process)
                     (if (buffer-live-p buffer)
                         (buffer-name buffer)
                       bs-khal-import-buffer-name)))
           :error)
          (when pending
            (bs-khal-import-events)))))))

(defun bs-khal--process-directory ()
  "Return an existing local directory for spawning imports."
  (cond
   ((and (stringp default-directory)
         (not (file-remote-p default-directory))
         (file-directory-p default-directory))
    default-directory)
   ((and (stringp temporary-file-directory)
         (file-directory-p temporary-file-directory))
    temporary-file-directory)
   (t "/")))

;;;###autoload
(defun bs-khal-import-events ()
  "Import calendar events in a background Emacs process.

When an import is already running, queue one additional import so
that changes which arrive during the current run are not lost."
  (interactive)
  (if (process-live-p bs-khal--import-process)
      (progn
        (setq bs-khal--import-pending t)
        (message
         "Calendar import already running; queued another import"))
    (let* ((default-directory (bs-khal--process-directory))
           (source-state (bs-khal--source-state))
           (command (bs-khal--worker-command))
           (buffer (get-buffer-create bs-khal-import-buffer-name))
           (process
            (progn
              (with-current-buffer buffer
                (let ((inhibit-read-only t))
                  (erase-buffer)))
              (make-process
               :name "bs-khal-import"
               :buffer buffer
               :command command
               :connection-type 'pipe
               :noquery t
               :sentinel #'bs-khal--import-sentinel))))
      (setq bs-khal--import-source-state source-state
            bs-khal--import-process process)
      (message "Calendar import started in the background")))
  bs-khal--import-process)

(defun bs-khal--import-if-changed ()
  "Import calendar events when their source state changed."
  (when (and bs-khal-calendar-directories
             (stringp khalel-import-org-file))
    (let ((source-state (bs-khal--source-state)))
      (when (if (process-live-p bs-khal--import-process)
                (not (equal source-state
                            bs-khal--import-source-state))
              (or (not (file-readable-p khalel-import-org-file))
                  (not (equal source-state
                              bs-khal--last-import-state))))
        (bs-khal-import-events)))))

(defun bs-khal--setup-import-check-timer ()
  "Configure the periodic calendar source check timer."
  (when (timerp bs-khal--import-check-timer)
    (cancel-timer bs-khal--import-check-timer))
  (setq bs-khal--import-check-timer nil
        bs-khal--last-import-state (bs-khal--read-import-state))
  (when (and bs-khal-calendar-directories
             (numberp bs-khal-import-check-interval)
             (> bs-khal-import-check-interval 0))
    (setq bs-khal--import-check-timer
          (run-at-time bs-khal-import-check-interval
                       bs-khal-import-check-interval
                       #'bs-khal--import-if-changed))))

;;;###autoload
(defun bs-khal-capture ()
  "Capture a new event for Khalel's default writable calendar."
  (interactive)
  (org-capture nil khalel-capture-key))

(defun bs-khal--after-export (success)
  "Start a background import after a successful export.

Return SUCCESS unchanged for the advised Khalel function."
  (when success
    (bs-khal-import-events))
  success)

(defun bs-khal--command-p (process program subcommand)
  "Return non-nil when PROCESS runs PROGRAM with SUBCOMMAND."
  (let ((command (process-command process)))
    (and (consp command)
         (stringp (car command))
         (stringp program)
         (string=
          (file-name-nondirectory (car command))
          (file-name-nondirectory program))
         (member subcommand (cdr command)))))

(defun bs-khal--after-khalel-process (process _event)
  "Import events after a successful Khalel PROCESS finishes."
  (when (and (eq (process-status process) 'exit)
             (zerop (process-exit-status process))
             (or (bs-khal--command-p
                  process (or khalel-khal-command "khal") "edit")
                 (bs-khal--command-p
                  process (or khalel-vdirsyncer-command "vdirsyncer")
                  "sync")))
    (bs-khal-import-events)))

;;;###autoload
(defun bs-khal-setup ()
  "Configure Khalel to refresh calendars through background imports."
  (setq khalel-import-events-after-capture nil
        khalel-import-events-after-vdirsyncer nil
        khalel-import-events-after-khal-edit nil)
  (when bs-khal-default-calendar
    (setq khalel-default-calendar bs-khal-default-calendar))
  (khalel-add-capture-template)
  (bs-khal--setup-import-check-timer)
  (bs-khal--import-if-changed)
  (unless (advice-member-p
           #'bs-khal--after-export
           'khalel-export-org-subtree-to-calendar)
    (advice-add 'khalel-export-org-subtree-to-calendar
                :filter-return #'bs-khal--after-export))
  (unless (advice-member-p
           #'bs-khal--after-khalel-process
           'khalel--run-after-process)
    (advice-add 'khalel--run-after-process
                :after #'bs-khal--after-khalel-process)))

(provide 'bs-khal)
;;; bs-khal.el ends here
