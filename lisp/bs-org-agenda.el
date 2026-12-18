;;; bs-org-agenda.el --- Org Agenda grid layout and GTD helpers  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Bingshan Chang

;; Author: Bingshan Chang <chang@bingshan.org>
;; Keywords: outlines, calendar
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

;; Pixel-aligned five-column grid layout, dual right rails, bold NOW
;; time marker, second-line borderless habit ribbons, vertical
;; breathing room, configurable window display, and span-aware GTD
;; skip predicates for `org-agenda'.

;;; Code:

(require 'calendar)
(require 'org)
(require 'org-agenda)
(require 'org-habit)
(require 'seq)
(require 'subr-x)
(require 'url-parse)

(declare-function browse-url "browse-url" (url &rest args))

(defgroup bs-org-agenda nil
  "Personal Org Agenda grid layout and GTD helpers."
  :group 'org-agenda
  :prefix "bs-org-agenda-")

(defcustom bs-org-agenda-prefix-cols 14
  "Maximum width in character columns for the left prefix column."
  :type 'natnum
  :group 'bs-org-agenda)

(defcustom bs-org-agenda-slot-max-cols 14
  "Maximum width in columns for the time/status slot column.
The effective width is never narrower than `01:30-02:15'."
  :type 'natnum
  :group 'bs-org-agenda)

(defcustom bs-org-agenda-meta-max-cols 24
  "Maximum width in columns for right-rail delegate/location metadata.
Set to 0 to omit right-rail metadata."
  :type 'natnum
  :group 'bs-org-agenda)

(defcustom bs-org-agenda-location-url-labels
  '(("\\(?:^\\|[.-]\\)zoom\\(?:[.-]\\|\\'\\)" . "Zoom")
    ("\\(?:^\\|\\.\\)meet\\.google\\.com\\'" . "Google Meet")
    ("\\(?:^\\|\\.\\)teams\\.\\(?:microsoft\\.com\\|live\\.com\\)\\'"
     . "Teams")
    ("\\(?:^\\|\\.\\)webex\\.com\\'" . "Webex")
    ("\\(?:^\\|\\.\\)feishu\\.cn\\'" . "Feishu")
    ("\\(?:^\\|\\.\\)larksuite\\.com\\'" . "Lark")
    ("\\(?:^\\|\\.\\)meeting\\.tencent\\.com\\'" . "Tencent Meeting")
    ("\\(?:^\\|\\.\\)voovmeeting\\.com\\'" . "VooV")
    ("\\(?:^\\|\\.\\)dingtalk\\.com\\'" . "DingTalk")
    ("\\(?:^\\|\\.\\)jit\\.si\\'" . "Jitsi")
    ("\\(?:^\\|\\.\\)whereby\\.com\\'" . "Whereby")
    ("\\(?:^\\|\\.\\)discord\\.\\(?:gg\\|com\\)\\'" . "Discord")
    ("\\(?:^\\|\\.\\)slack\\.com\\'" . "Slack")
    ("\\(?:^\\|\\.\\)gather\\.town\\'" . "Gather"))
  "Alist mapping URL hostname regexps to short location labels.
Matching is case-insensitive against the hostname of URLs found in
an entry's `LOCATION' property.  Unmatched URLs fall back to their
hostname with any leading `www.' stripped."
  :type '(alist :key-type regexp :value-type string)
  :group 'bs-org-agenda)

(defcustom bs-org-agenda-column-gap 1.5
  "Uniform horizontal gap in character widths between agenda columns."
  :type 'number
  :group 'bs-org-agenda)

(defcustom bs-org-agenda-margin-cols 2
  "Left and right outer margin in columns for agenda buffers."
  :type 'natnum
  :group 'bs-org-agenda)

(defcustom bs-org-agenda-line-spacing 0.18
  "Buffer-local `line-spacing' applied to `*Org Agenda*' buffers."
  :type '(choice (const :tag "Default" nil)
                 number)
  :group 'bs-org-agenda)

(defconst bs-org-agenda--buffer-name-re
  "\\`\\*Org Agenda\\(?:([^z-a]*)\\)?\\*\\'"
  "Regexp matching standard and sticky `org-agenda' buffer names.")

(defvar bs-org-agenda--setup-done nil
  "Non-nil once `bs-org-agenda-setup' has been called.")

(defvar bs-org-agenda--display-buffer-entry nil
  "Rule currently installed in `display-buffer-alist'.")

(defvar bs-org-agenda-display-buffer-action)

(defun bs-org-agenda--buffer-match-p (buffer _action)
  "Return non-nil if BUFFER is an `org-agenda' buffer."
  (let ((name (if (bufferp buffer) (buffer-name buffer) buffer))
        (buf (get-buffer buffer))
        (case-fold-search nil))
    (or (and (stringp name)
             (or (and (boundp 'org-agenda-buffer-name)
                      (stringp org-agenda-buffer-name)
                      (string= name org-agenda-buffer-name))
                 (and (boundp 'org-agenda-buffer-tmp-name)
                      (stringp org-agenda-buffer-tmp-name)
                      (string= name org-agenda-buffer-tmp-name))
                 (string-match-p bs-org-agenda--buffer-name-re name)))
        (and (buffer-live-p buf)
             (with-current-buffer buf
               (derived-mode-p 'org-agenda-mode))))))

(defun bs-org-agenda--window-owned-p (win buf)
  "Return non-nil if WIN was created for BUF, not reused over one."
  (and (eq (nth 3 (window-parameter win 'quit-restore)) buf)
       (not (eq (nth 3 (window-parameter win 'quit-restore-prev))
                buf))))

(defun bs-org-agenda--window-height-wrapper (win)
  "Mark WIN as managed and invoke the configured height function."
  (let* ((action (default-value
                  'bs-org-agenda-display-buffer-action))
         (alist (and (consp action)
                     (listp (cdr action))
                     (cdr action)))
         (height-fn (cdr-safe (assq 'window-height alist))))
    (when (and (functionp height-fn)
               (not (eq height-fn
                        #'bs-org-agenda--window-height-wrapper))
               (bs-org-agenda--window-owned-p
                win (window-buffer win)))
      (set-window-parameter win 'bs-org-agenda--managed t)
      (funcall height-fn win))))

(defun bs-org-agenda--managed-display-entry-p (entry)
  "Return non-nil if `display-buffer-alist' ENTRY is managed here."
  (or (and bs-org-agenda--display-buffer-entry
           (equal entry bs-org-agenda--display-buffer-entry))
      (and (consp entry)
           (eq (car entry) #'bs-org-agenda--buffer-match-p))))

(defun bs-org-agenda--sync-display-buffer-alist (action)
  "Install, update, or remove the managed display rule for ACTION."
  (setq display-buffer-alist
        (seq-remove #'bs-org-agenda--managed-display-entry-p
                    display-buffer-alist)
        bs-org-agenda--display-buffer-entry nil)
  (when (consp action)
    (let* ((fns (car action))
           (alist (and (listp (cdr action)) (cdr action)))
           (height-fn (cdr-safe (assq 'window-height alist)))
           (wrapper #'bs-org-agenda--window-height-wrapper)
           (final-alist
            (if (and (functionp height-fn)
                     (not (eq height-fn wrapper)))
                (cons (cons 'window-height wrapper)
                      (assq-delete-all 'window-height
                                       (copy-alist alist)))
              (copy-alist alist)))
           (entry (cons #'bs-org-agenda--buffer-match-p
                        (cons fns final-alist))))
      (setq bs-org-agenda--display-buffer-entry entry)
      (push entry display-buffer-alist))))

(defun bs-org-agenda--set-display-buffer-action (sym val)
  "Set SYM to VAL and refresh the managed display rule if active."
  ;; Match `default-value' readers and active `display-buffer-alist'.
  (set-default sym val)
  (when bs-org-agenda--setup-done
    (bs-org-agenda--sync-display-buffer-alist val)))

(defcustom bs-org-agenda-display-buffer-action
  '((display-buffer-reuse-window display-buffer-at-bottom))
  "Action used to display `org-agenda' buffers when setup is active.
Installed into `display-buffer-alist' by `bs-org-agenda-setup' to
match `org-agenda' buffers (including sticky and custom-named ones).
Set to nil to leave `display-buffer-alist' untouched.  When changing
this option after `bs-org-agenda-setup', use `setopt', Customize, or
call `bs-org-agenda-setup' again so the rule stays synchronized.

By default, agenda buffers reuse an existing window or open at the
bottom of the frame using Emacs's default height, avoiding bottom
side-window slot 0 used by `transient' popups.  If the action alist
sets `window-height' to a function (such as `fit-window-to-buffer'),
`bs-org-agenda-align-columns' invokes it again after finalization on
windows created for the agenda buffer so sizing reflects the
populated content.

Note that `org-agenda-window-setup' defaults to `reorganize-frame',
under which `org-agenda-fit-window-to-buffer' overrides non-function
heights (as well as sticky-reopen, interactive limit, and append
resizes).  Set `org-agenda-window-setup' to `other-window' for pure
`display-buffer' height behavior; when `display-buffer' is invoked,
this rule takes precedence over `org-agenda-window-setup' placement."
  :type '(choice (const :tag "Do not configure" nil)
                 (cons (choice function
                               (repeat :tag "Functions" function))
                       alist))
  :risky t
  :initialize #'custom-initialize-default
  :set #'bs-org-agenda--set-display-buffer-action
  :group 'bs-org-agenda)

(defconst bs-org-agenda-day-prefix
  "  %(bs-org-agenda-prefix-context)\u200b %?-12t% s\u200c "
  "Prefix format for agenda timeline rows.
The ASCII spaces after U+200B and U+200C preserve plain-text word
boundaries and let `org-modern-agenda' recognize TODO keywords before
the alignment pass folds them.")

(defconst bs-org-agenda-gtd-prefix
  (concat "  %(bs-org-agenda-prefix-context)\u200b "
          "%(bs-org-agenda-gtd-slot)\u200c ")
  "Prefix format for GTD list rows.
The ASCII spaces after U+200B and U+200C preserve plain-text word
boundaries and let `org-modern-agenda' recognize TODO keywords before
the alignment pass folds them.")

(defface bs-org-agenda-habit-done
  '((((background dark))
     :background "#2f6f3e" :box nil :height 0.78)
    (t
     :background "#8adf80" :box nil :height 0.78))
  "Face for completed cells in the second-line habit ribbon."
  :group 'bs-org-agenda)

(defface bs-org-agenda-habit-missed
  '((((background dark))
     :background "#6e2b2b" :box nil :height 0.78)
    (t
     :background "#ffcfbf" :box nil :height 0.78))
  "Face for missed or overdue cells in the second-line habit ribbon."
  :group 'bs-org-agenda)

(defface bs-org-agenda-habit-today
  '((((background dark))
     :background "#2b4f8c" :box nil :height 0.78)
    (t
     :background "#bfc9ff" :box nil :height 0.78))
  "Face for the current-day cell in the second-line habit ribbon."
  :group 'bs-org-agenda)

(defface bs-org-agenda-habit-idle
  '((((background dark))
     :background "#262626" :box nil :height 0.78)
    (t
     :background "#f2f2f2" :box nil :height 0.78))
  "Face for not-due cells in the second-line habit ribbon."
  :group 'bs-org-agenda)

(defface bs-org-agenda-habit-future
  '((((background dark))
     :background "#383838" :box nil :height 0.78)
    (t
     :background "#e0e0e0" :box nil :height 0.78))
  "Face for upcoming cells in the second-line habit ribbon."
  :group 'bs-org-agenda)

(defvar-local bs-org-agenda--last-measured nil
  "Cached column pixel metrics from the last full agenda finalize.")

(defun bs-org-agenda--apply-window-height (win)
  "Re-apply a function-valued `window-height' on managed WIN."
  (when-let* ((bs-org-agenda--setup-done)
              ((window-live-p win))
              ((eq (window-buffer win) (current-buffer)))
              ((window-parameter win 'bs-org-agenda--managed))
              (qr (window-parameter win 'quit-restore))
              ((memq (car-safe qr) '(window same)))
              ((eq (nth 1 qr) 'window))
              ((bs-org-agenda--window-owned-p win (current-buffer)))
              ((not (window-full-height-p win)))
              (action (default-value
                       'bs-org-agenda-display-buffer-action))
              ((consp action))
              (alist (cdr action))
              ((listp alist))
              (height-fn (cdr-safe (assq 'window-height alist)))
              ((functionp height-fn))
              ((not (eq height-fn
                        #'bs-org-agenda--window-height-wrapper))))
    (let* ((preserve-size (cdr-safe (assq 'preserve-size alist)))
           (saved-w (window-preserved-size win t))
           (saved-h (window-preserved-size win nil))
           (old-w (window-body-width win t))
           (old-h (window-body-height win t))
           (clear-w (and (numberp saved-w) (= saved-w old-w)))
           (clear-h (and (numberp saved-h) (= saved-h old-h)))
           (preserve-w (and (or (car-safe preserve-size) clear-w) t))
           (preserve-h (and (or (cdr-safe preserve-size) clear-h) t)))
      (save-restriction
        (widen)
        (unwind-protect
            (progn
              ;; Clear any stale entry from another buffer before
              ;; `height-fn' can rewrite its buffer slot via
              ;; `window-preserve-size', and clear active preserved
              ;; width/height so vertical sizing can update (avoiding
              ;; Emacs's `fit-window-to-buffer' bug where preserved
              ;; width blocks vertical resizing).
              (unless (eq (car-safe (window-parameter
                                     win 'window-preserved-size))
                          (current-buffer))
                (set-window-parameter win 'window-preserved-size nil))
              (when clear-w
                (window-preserve-size win t nil))
              (when clear-h
                (window-preserve-size win nil nil))
              (ignore-errors (funcall height-fn win)))
          (when (and (window-live-p win)
                     (eq (window-buffer win) (current-buffer))
                     (or preserve-w preserve-h))
            (unless (eq (car-safe (window-parameter
                                   win 'window-preserved-size))
                        (current-buffer))
              (set-window-parameter win 'window-preserved-size nil))
            ;; Leave untouched inactive preserved sizes alone when the
            ;; corresponding axis did not change.
            (when (and preserve-w
                       (or (null (window-preserved-size win t))
                           (/= (window-body-width win t) old-w)))
              (window-preserve-size win t t))
            (when (and preserve-h
                       (or (null (window-preserved-size win nil))
                           (/= (window-body-height win t) old-h)))
              (window-preserve-size win nil t))))))))

(defun bs-org-agenda--unfiltered-copy (str)
  "Return STR with `org-filtered' invisibility stripped for width.
When `org-link-descriptive' is non-nil, restore `org-link'
invisibility on Org bracket-link syntax hidden by filtering."
  (if (text-property-any
       0 (length str) 'invisible 'org-filtered str)
      (let ((copy (copy-sequence str))
            (pos 0)
            (len (length str)))
        (while (< pos len)
          (let ((next (or (next-single-property-change
                           pos 'invisible copy)
                          len)))
            (when (eq (get-text-property pos 'invisible copy)
                      'org-filtered)
              (remove-text-properties
               pos next '(invisible nil) copy))
            (setq pos next)))
        (when (and (bound-and-true-p org-link-descriptive)
                   (boundp 'org-link-bracket-re))
          (let ((mpos 0))
            (while (string-match org-link-bracket-re copy mpos)
              (let ((mb (match-beginning 0))
                    (me (match-end 0))
                    (t-beg (match-beginning 1))
                    (t-end (match-end 1))
                    (d-beg (match-beginning 2))
                    (d-end (match-end 2)))
                (if d-beg
                    (progn
                      (put-text-property
                       mb d-beg 'invisible 'org-link copy)
                      (put-text-property
                       d-end me 'invisible 'org-link copy))
                  (put-text-property
                   mb t-beg 'invisible 'org-link copy)
                  (put-text-property
                   t-end me 'invisible 'org-link copy))
                (setq mpos me)))))
        copy)
    str))

(defun bs-org-agenda--string-pixel-width (str)
  "Return pixel width of STR ignoring `org-filtered' invisibility."
  (string-pixel-width (bs-org-agenda--unfiltered-copy str)))

(defun bs-org-agenda--trim-right-pos (str end min-len)
  "Return index <= END trimmed of trailing spaces down to MIN-LEN.
STR is the string being scanned."
  (while (and (> end min-len)
              (memq (aref str (1- end)) '(?\s ?\t)))
    (setq end (1- end)))
  end)

(defun bs-org-agenda--trim-right-to (str min-len)
  "Trim trailing spaces and tabs from STR down to at least MIN-LEN."
  (substring str 0 (bs-org-agenda--trim-right-pos
                    str (length str) min-len)))

(defun bs-org-agenda--truncate-link-at (str lo ell)
  "Truncate STR at LO with ELL, keeping split Org links verbatim.
Hides the truncated tail with a `display' property so `org-open'
and `org-agenda-open-link' continue to match the source entry.
Return nil if LO does not split an active descriptive Org link."
  (when (and (bound-and-true-p org-link-descriptive)
             (boundp 'org-link-bracket-re))
    (let ((pos 0)
          (result nil))
      (while (and (not result)
                  (< pos lo)
                  (string-match org-link-bracket-re str pos))
        (let* ((mb (match-beginning 0))
               (me (match-end 0))
               (vis-beg (or (match-beginning 2) (match-beginning 1)))
               (vis-end (or (match-end 2) (match-end 1))))
          (if (and (< mb lo) (< lo me)
                   (memq (get-text-property mb 'invisible str)
                         '(org-link org-filtered)))
              (setq result
                    (cond
                     ((<= lo vis-beg)
                      (concat
                       (bs-org-agenda--trim-right-to
                        (substring str 0 mb) 0)
                       ell))
                     ((>= lo vis-end)
                      (concat (substring str 0 me) ell))
                     (t
                      (let ((cut (bs-org-agenda--trim-right-pos
                                  str lo vis-beg)))
                        (if (= cut vis-beg)
                            (concat
                             (bs-org-agenda--trim-right-to
                              (substring str 0 mb) 0)
                             ell)
                          (concat
                           (substring str 0 cut)
                           (propertize
                            (substring str cut vis-end)
                            'display ell)
                           (substring str vis-end me)))))))
            (setq pos me))))
      result)))

(defun bs-org-agenda--truncate-to-px (str max-px)
  "Truncate propertized STR with `…' so its pixel width <= MAX-PX."
  (let ((meas (bs-org-agenda--unfiltered-copy str)))
    (if (<= (string-pixel-width meas) max-px)
        str
      (let* ((ell (propertize "…" 'face 'shadow))
             (budget (max 0 (- max-px (string-pixel-width ell))))
             (lo 0)
             (hi (length str)))
        (while (< lo hi)
          (let ((mid (/ (+ lo hi 1) 2)))
            (if (<= (string-pixel-width (substring meas 0 mid))
                    budget)
                (setq lo mid)
              (setq hi (1- mid)))))
        (or (bs-org-agenda--truncate-link-at str lo ell)
            (concat
             (bs-org-agenda--trim-right-to (substring str 0 lo) 0)
             ell))))))

(defun bs-org-agenda--prefix-max-px ()
  "Return the maximum prefix width in pixels for the selected frame."
  (* bs-org-agenda-prefix-cols
     (max 1 (frame-char-width (selected-frame)))))

;;;###autoload
(defun bs-org-agenda-prefix-context ()
  "Return pixel-bounded project, area, or category prefix label."
  (if (not (derived-mode-p 'org-mode))
      ""
    (let* ((project (org-entry-get (point) "ORG_GTD_PROJECT"))
           (cat (org-get-category (point)))
           (label (cond
                   ((and project (not (string-empty-p project)))
                    project)
                   ((and cat (not (string-empty-p cat)))
                    cat)
                   (t "—"))))
      (propertize
       (bs-org-agenda--truncate-to-px
        (string-trim label) (bs-org-agenda--prefix-max-px))
       'face 'shadow
       'bs-org-agenda-face 'shadow))))

;;;###autoload
(defun bs-org-agenda-day-slot ()
  "Return a uniform slot label for untimed agenda timeline rows."
  (if (not (derived-mode-p 'org-mode))
      ""
    (let ((gtd (org-entry-get (point) "ORG_GTD")))
      (cond
       ((equal (org-entry-get (point) "STYLE") "habit")
        (propertize "Habit" 'face 'shadow))
       ((equal gtd "Delegated")
        (propertize "Delegated" 'face 'shadow))
       ((equal gtd "Tickler")
        (propertize "Tickler" 'face 'shadow))
       ((org-entry-get (point) "DEADLINE")
        "")
       (t
        (propertize "All day" 'face 'shadow))))))

;;;###autoload
(defun bs-org-agenda-gtd-slot ()
  "Return compact due or effort label for GTD list rows."
  (if (not (derived-mode-p 'org-mode))
      ""
    (let* ((gtd-ts (org-entry-get (point) "ORG_GTD_TIMESTAMP"))
           (effort (org-entry-get (point) "Effort"))
           (today (org-today)))
      (cond
       ((and gtd-ts
             (string-match
              "<\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)"
              gtd-ts))
        (let ((diff
               (- (org-time-string-to-absolute
                   (match-string 1 gtd-ts))
                  today)))
          (cond
           ((< diff 0)
            (propertize (format "Over %dd" (- diff))
                        'face 'org-warning
                        'bs-org-agenda-face 'org-warning))
           ((= diff 0)
            (propertize "Today"
                        'face 'shadow
                        'bs-org-agenda-face 'shadow))
           (t
            (propertize (format "In %dd" diff)
                        'face 'shadow
                        'bs-org-agenda-face 'shadow)))))
       ((and effort (not (string-empty-p effort)))
        (propertize effort
                    'face 'shadow
                    'bs-org-agenda-face 'shadow))
       (t "")))))

(defun bs-org-agenda--open-aux-url (&optional event)
  "Open the URL attached to right-rail metadata at point or EVENT."
  (interactive (list last-input-event))
  (let* ((url
          (if (mouse-event-p event)
              (let* ((posn (event-start event))
                     (win (posn-window posn))
                     (pos (posn-point posn)))
                (when (and (window-live-p win) (integerp pos))
                  (with-current-buffer (window-buffer win)
                    (when (and (>= pos (point-min))
                               (< pos (point-max)))
                      (get-text-property
                       pos 'bs-org-agenda-aux-url)))))
            (get-text-property (point) 'bs-org-agenda-aux-url))))
    (if (and (stringp url) (not (string-empty-p url)))
        (browse-url url)
      (user-error "No location URL at point"))))

(defvar bs-org-agenda--aux-link-map
  (let ((map (make-sparse-keymap)))
    (define-key map [mouse-2] #'bs-org-agenda--open-aux-url)
    (define-key map [return] #'bs-org-agenda--open-aux-url)
    (define-key map (kbd "RET") #'bs-org-agenda--open-aux-url)
    map)
  "Keymap active on clickable URL metadata in agenda rows.")

(defconst bs-org-agenda--bare-url-re
  (concat "https?://[^ \t\n\r<>\"'—–·"
          "，。；：！？、（）【】《》「」『』“”‘’]+")
  "Regexp matching a candidate bare HTTP(S) URL in location text.")

(defconst bs-org-agenda--url-delims
  (append (concat " \t\n\r([{<)]}>\"',;—–·"
                  "：！？）】》」』”’"
                  "（【《「『“‘，。；、")
          nil)
  "Characters that delimit the start of a token before a bare URL.")

(defun bs-org-agenda--url-boundary-p (text pos)
  "Return non-nil if POS in TEXT is a valid start for a bare URL."
  (or (= pos 0)
      (let ((ch (aref text (1- pos))))
        (and (not (or (and (>= ch ?a) (<= ch ?z))
                      (and (>= ch ?A) (<= ch ?Z))
                      (and (>= ch ?0) (<= ch ?9))
                      (memq ch '(?+ ?_))))
             (let ((start pos))
               (while (and (> start 0)
                           (not (memq (aref text (1- start))
                                      bs-org-agenda--url-delims)))
                 (setq start (1- start)))
               (let ((tok (substring text start pos))
                     (case-fold-search t))
                 (not
                  (or (string-match-p
                       "\\(?:\\`\\|:\\)[a-z][a-z0-9+.-]*\\'" tok)
                      (string-match-p
                       (concat "\\(?:\\`\\|:\\)[a-z][a-z0-9+.-]*:"
                               "\\(?://\\|[^ \t\n\r]*[?/]\\)")
                       tok)
                      (string-match-p
                       "\\(?:\\`\\|:\\)mailto:" tok)))))))))

(defun bs-org-agenda--valid-ipv4-p (str)
  "Return non-nil if STR is a valid dotted-quad IPv4 literal."
  (let ((parts (split-string str "\\." nil)))
    (and (= (length parts) 4)
         (seq-every-p
          (lambda (oct)
            (and (string-match-p "\\`[0-9]\\{1,3\\}\\'" oct)
                 (or (= (length oct) 1)
                     (not (eq (aref oct 0) ?0)))
                 (<= (string-to-number oct) 255)))
          parts))))

(defun bs-org-agenda--valid-ipv6-p (inner)
  "Return non-nil if INNER is a valid IPv6 literal without brackets."
  (when (and (not (string-empty-p inner))
             (string-match-p "\\`[0-9a-f:.]+\\'" inner)
             (not (string-search ":::" inner))
             (not (and (string-prefix-p ":" inner)
                       (not (string-prefix-p "::" inner))))
             (not (and (string-suffix-p ":" inner)
                       (not (string-suffix-p "::" inner)))))
    (let* ((halves (split-string inner "::" nil))
           (has-elide (= (length halves) 2)))
      (when (<= (length halves) 2)
        (let ((total 0)
              (ok t)
              (idx 0))
          (dolist (half halves)
            (let ((is-last (= idx (1- (length halves)))))
              (unless (string-empty-p half)
                (let* ((groups (split-string half ":" nil))
                       (gcount (length groups))
                       (gidx 0))
                  (dolist (grp groups)
                    (cond
                     ((and is-last
                           (= gidx (1- gcount))
                           (string-search "." grp))
                      (if (bs-org-agenda--valid-ipv4-p grp)
                          (setq total (+ total 2))
                        (setq ok nil)))
                     ((string-match-p "\\`[0-9a-f]\\{1,4\\}\\'" grp)
                      (setq total (1+ total)))
                     (t
                      (setq ok nil)))
                    (setq gidx (1+ gidx))))))
            (setq idx (1+ idx)))
          (and ok (if has-elide (<= total 7) (= total 8))))))))

(defun bs-org-agenda--valid-url-host (url)
  "Return normalized lowercase hostname of HTTP(S) URL, or nil."
  (when (and (stringp url)
             (not (string-match-p "[\n\r]" url))
             (let ((case-fold-search t))
               (and (string-match
                     "\\`https?://\\(?:[^/?#@]+@\\)?\\([^/?#]+\\)"
                     url)
                    (not (string-search "%" (match-string 1 url))))))
    (let* ((parsed (url-generic-parse-url url))
           (type (url-type parsed))
           (user (url-user parsed))
           (pass (url-password parsed))
           (port (url-portspec parsed))
           (host (url-host parsed)))
      (when (and (stringp type)
                 (member (downcase type) '("http" "https"))
                 (not (and (stringp user)
                           (string-match-p "[ \t[:cntrl:]]" user)))
                 (not (and (stringp pass)
                           (string-match-p "[ \t[:cntrl:]]" pass)))
                 (or (null port)
                     (and (integerp port)
                          (<= 1 port)
                          (<= port 65535)))
                 (stringp host))
        (let ((down (downcase host)))
          (cond
           ;; Bracketed IPv6 literal, e.g. [::1] or [2001:db8::1].
           ((and (string-prefix-p "[" down)
                 (string-suffix-p "]" down))
            (when (bs-org-agenda--valid-ipv6-p
                   (substring down 1 (1- (length down))))
              down))
           (t
            ;; Strip at most one trailing FQDN dot.
            (let* ((trailing-dot (string-suffix-p "." down))
                   (clean (if trailing-dot
                              (substring down 0 (1- (length down)))
                            down))
                   (labels (split-string clean "\\." nil)))
              (when (and (not (string-empty-p clean))
                         (not (string-prefix-p "." clean))
                         (not (string-suffix-p "." clean))
                         (seq-every-p
                          (lambda (lbl)
                            (and (not (string-empty-p lbl))
                                 (not (string-prefix-p "-" lbl))
                                 (not (string-suffix-p "-" lbl))
                                 (string-match-p
                                  "\\`[[:alnum:]-]+\\'" lbl)))
                          labels)
                         (or (not (seq-every-p
                                   (lambda (c)
                                     (eq (get-char-code-property
                                          c 'general-category)
                                         'Nd))
                                   (car (last labels))))
                             (and (not trailing-dot)
                                  (bs-org-agenda--valid-ipv4-p
                                   clean))))
                clean)))))))))

(defun bs-org-agenda--url-label (url)
  "Return a compact platform or hostname label for URL."
  (let ((host (bs-org-agenda--valid-url-host url)))
    (if host
        (let* ((case-fold-search t)
               (match
                (seq-some
                 (lambda (entry)
                   (when (string-match-p (car entry) host)
                     (cdr entry)))
                 bs-org-agenda-location-url-labels)))
          (or match
              (let ((short (string-remove-prefix "www." host)))
                (if (string-search "." short) short host))))
      url)))

(defun bs-org-agenda--trim-url-tail (url)
  "Strip unbalanced closers and trailing punctuation from URL."
  (let ((len (length url))
        (i 0)
        (parens 0)
        (brackets 0)
        (braces 0)
        (end nil))
    (while (and (< i len) (not end))
      (pcase (aref url i)
        (?\( (setq parens (1+ parens)))
        (?\) (if (> parens 0)
                 (setq parens (1- parens))
               (setq end i)))
        (?\[ (setq brackets (1+ brackets)))
        (?\] (if (> brackets 0)
                 (setq brackets (1- brackets))
               (setq end i)))
        (?\{ (setq braces (1+ braces)))
        (?\} (if (> braces 0)
                 (setq braces (1- braces))
               (setq end i))))
      (setq i (1+ i)))
    (setq end (or end len))
    (while (and (> end 0)
                (memq (aref url (1- end))
                      '(?. ?, ?\; ?: ?! ??)))
      (setq end (1- end)))
    (substring url 0 end)))

(defun bs-org-agenda--shorten-bare-urls (text)
  "Replace valid bare HTTP(S) URLs in TEXT with compact labels."
  (let ((case-fold-search t)
        (pos 0)
        (len (length text))
        (parts nil))
    (while (< pos len)
      (if (string-match bs-org-agenda--bare-url-re text pos)
          (let* ((mb (match-beginning 0))
                 (raw-url (match-string 0 text))
                 (clean-url (bs-org-agenda--trim-url-tail raw-url))
                 (next-pos (+ mb (length clean-url))))
            (when (> mb pos)
              (push (substring text pos mb) parts))
            (if (and (bs-org-agenda--url-boundary-p text mb)
                     (bs-org-agenda--valid-url-host clean-url))
                (push (bs-org-agenda--url-label clean-url) parts)
              (push clean-url parts))
            (setq pos next-pos))
        (push (substring text pos) parts)
        (setq pos len)))
    (apply #'concat (nreverse parts))))

(defun bs-org-agenda--after-alnum-p (text idx)
  "Return non-nil if IDX in TEXT is immediately preceded by alnum."
  (and (> idx 0)
       (string-match-p "\\`[[:alnum:]]\\'"
                       (substring text (1- idx) idx))))

(defun bs-org-agenda--apostrophe-p (text idx)
  "Return non-nil if IDX in TEXT is a word-internal apostrophe."
  (and (eq (aref text idx) ?')
       (bs-org-agenda--after-alnum-p text idx)
       (< (1+ idx) (length text))
       (string-match-p "\\`[[:alnum:]]\\'"
                       (substring text (1+ idx) (+ idx 2)))))

(defun bs-org-agenda--strip-empty-quotes (text quote-re)
  "Strip symmetric quote wrappers matching QUOTE-RE from TEXT.
Track open-quote state while ignoring apostrophes so closing quotes
or possessives never merge separate phrases."
  (let ((pos 0)
        (len (length text))
        (parts nil))
    (while (< pos len)
      (if (string-match quote-re text pos)
          (let* ((mb (match-beginning 0))
                 (me (match-end 0))
                 (qch (aref text mb))
                 (in-quote nil)
                 (i 0))
            (while (< i mb)
              (when (eq (aref text i) qch)
                (unless (and (eq qch ?')
                             (or (bs-org-agenda--apostrophe-p text i)
                                 (and (not in-quote)
                                      (bs-org-agenda--after-alnum-p
                                       text i))))
                  (setq in-quote (not in-quote))))
              (setq i (1+ i)))
            (when (> mb pos)
              (push (substring text pos mb) parts))
            (if (and (not in-quote)
                     (not (and (eq qch ?')
                               (bs-org-agenda--after-alnum-p
                                text mb))))
                (push "\0" parts)
              (push (substring text mb (1+ mb)) parts)
              (setq me (1+ mb)))
            (setq pos me))
        (push (substring text pos) parts)
        (setq pos len)))
    (apply #'concat (nreverse parts))))

(defun bs-org-agenda--clean-location-rest (text)
  "Clean non-URL location fragment TEXT after removing a URL.
Only wrappers enclosing the NUL removal sentinel are stripped so
ordinary quoted or parenthesized phrases stay intact."
  (let* ((s text)
         (sep " \t\n\r.,;:/|·–—，。；：、-")
         (wrap-sep " \t\n\r.,;:/|·–—，。；：！？、!?-")
         (pad (concat "[" wrap-sep "]*"))
         (hole (concat pad "\0" pad))
         (asym-re
          (concat "(" hole ")"
                  "\\|\\[" hole "\\]\\[" pad "\\]"
                  "\\|\\[" hole "\\]"
                  "\\|{" hole "}"
                  "\\|<" hole ">"
                  "\\|（" hole "）"
                  "\\|【" hole "】"
                  "\\|《" hole "》"
                  "\\|「" hole "」"
                  "\\|『" hole "』"
                  "\\|“" hole "”"
                  "\\|‘" hole "’"))
         (quote-re (concat "\"" hole "\"\\|'" hole "'"))
         (open-re
          (concat "\\([([{<（【《「『“‘]\\)[" wrap-sep "]*"
                  "\0[" wrap-sep "]*"))
         (close-re
          (concat "[" sep "]*\0[" wrap-sep "]*"
                  "\\([])}>）】》」』”’]\\)"))
         (sep-ch ",;:/|·–—，；：、-")
         (term-ch ".!?。！？")
         (term-sep-re
          (concat "[ \t\n\r]*[" sep-ch "]+[ \t\n\r]*\0[ \t\n\r]*"
                  "\\([" term-ch "]\\)"))
         (dup-sep-re
          (concat "\\([" term-ch sep-ch "]\\)[ \t\n\r]*\0[ \t\n\r]*"
                  "[" term-ch sep-ch "]+"))
         (punct-re
          (concat "[ \t\n\r]*\0[ \t\n\r]*"
                  "\\([.,;:!?，。；：！？、]\\)"))
         (trim-re (concat "\\`[" wrap-sep "]+\\|[" sep "]+\\'"))
         (prev nil))
    (while (not (equal s prev))
      (setq prev s
            s (replace-regexp-in-string asym-re "\0" s)
            s (bs-org-agenda--strip-empty-quotes s quote-re)))
    (setq s (replace-regexp-in-string open-re "\\1" s))
    (setq s (replace-regexp-in-string close-re "\\1" s))
    (setq s (replace-regexp-in-string term-sep-re "\\1" s))
    (setq s (replace-regexp-in-string dup-sep-re "\\1" s))
    (setq s (replace-regexp-in-string punct-re "\\1" s))
    (setq s (replace-regexp-in-string "[ \t\n\r\0]+" " " s))
    (replace-regexp-in-string trim-re "" s)))

(defun bs-org-agenda--parse-location (loc)
  "Parse raw `LOCATION' string LOC into display text and optional URL.
Return a plist with `:display', `:url', and `:raw'."
  (let* ((case-fold-search t)
         (raw (replace-regexp-in-string
               "[ \t\n\r\0]+" " " (string-trim loc)))
         (chunks nil)
         (pos 0)
         (len (length raw))
         (primary-url nil)
         (primary-label nil)
         (has-other-link nil)
         (rest-parts nil))
    ;; Pass 1: split Org bracket links using `org-link-bracket-re'.
    (while (< pos len)
      (if (string-match org-link-bracket-re raw pos)
          (let* ((mb (match-beginning 0))
                 (me (match-end 0))
                 (g1 (match-string 1 raw))
                 (g2 (match-string 2 raw))
                 (target (string-trim (org-link-unescape g1)))
                 (clean-desc (and g2 (string-trim g2))))
            (when (> mb pos)
              (push (cons 'text (substring raw pos mb)) chunks))
            (if (bs-org-agenda--valid-url-host target)
                (push (list 'http-link target clean-desc) chunks)
              (setq has-other-link t)
              (push (list 'other-link
                          (if (and clean-desc
                                   (not (string-empty-p clean-desc)))
                              clean-desc
                            target))
                    chunks))
            (setq pos me))
        (push (cons 'text (substring raw pos)) chunks)
        (setq pos len)))
    ;; Pass 2: extract primary HTTP(S) URL and shorten any extras.
    (dolist (chunk (nreverse chunks))
      (pcase (car chunk)
        ('http-link
         (let* ((target (nth 1 chunk))
                (desc (nth 2 chunk))
                (short-desc
                 (when (and desc (not (string-empty-p desc)))
                   (bs-org-agenda--shorten-bare-urls desc)))
                (lbl (if (and short-desc
                              (not (string-empty-p short-desc)))
                         short-desc
                       (bs-org-agenda--url-label target))))
           (if (null primary-url)
               (progn
                 (setq primary-url target
                       primary-label lbl)
                 (push "\0" rest-parts))
             (push lbl rest-parts))))
        ('other-link
         (push (cons 'other-link (nth 1 chunk)) rest-parts))
        ('text
         (let* ((txt (cdr chunk))
                (tpos 0)
                (tlen (length txt)))
           (while (< tpos tlen)
             (if (string-match bs-org-agenda--bare-url-re txt tpos)
                 (let* ((mb (match-beginning 0))
                        (raw-url (match-string 0 txt))
                        (clean-url
                         (bs-org-agenda--trim-url-tail raw-url))
                        (next-pos (+ mb (length clean-url))))
                   (when (> mb tpos)
                     (push (substring txt tpos mb) rest-parts))
                   (if (and (bs-org-agenda--url-boundary-p txt mb)
                            (bs-org-agenda--valid-url-host clean-url))
                       (let ((lbl (bs-org-agenda--url-label
                                   clean-url)))
                         (if (null primary-url)
                             (progn
                               (setq primary-url clean-url
                                     primary-label lbl)
                               (push "\0" rest-parts))
                           (push lbl rest-parts)))
                     (push clean-url rest-parts))
                   (setq tpos next-pos))
               (push (substring txt tpos) rest-parts)
               (setq tpos tlen)))))))
    (cond
     (primary-url
      (let* ((rest-raw
              (mapconcat
               (lambda (part)
                 (if (consp part)
                     (bs-org-agenda--shorten-bare-urls (cdr part))
                   part))
               (nreverse rest-parts)
               ""))
             (rest (bs-org-agenda--clean-location-rest rest-raw))
             (label-in-rest
              (with-syntax-table (standard-syntax-table)
                (let ((label-re
                       (concat
                        (when (string-match-p "\\`\\w" primary-label)
                          "\\<")
                        (regexp-quote primary-label)
                        (when (string-match-p "\\w\\'" primary-label)
                          "\\>"))))
                  (string-match-p label-re rest))))
             (display
              (cond
               ((string-empty-p rest) primary-label)
               (label-in-rest rest)
               (t (format "%s (%s)" rest primary-label)))))
        (list :display display :url primary-url :raw raw)))
     (has-other-link
      (let* ((joined
              (mapconcat
               (lambda (part)
                 (if (consp part)
                     (bs-org-agenda--shorten-bare-urls (cdr part))
                   part))
               (nreverse rest-parts)
               ""))
             (clean (string-trim
                     (replace-regexp-in-string
                      "[ \t\n\r\0]+" " " joined))))
        (list :display (if (string-empty-p clean) raw clean)
              :url nil
              :raw raw)))
     (t
      (list :display raw :url nil :raw raw)))))

(defconst bs-org-agenda--aux-link-mouse-face
  '(highlight (:underline t))
  "Mouse hover face for clickable URL metadata in agenda rows.")

(defun bs-org-agenda--guard-aux-colon (str)
  "Append an invisible word joiner if STR ends with a colon.
This prevents `org-agenda-align-tags' and `org-modern-agenda' from
matching trailing `:token:' inside right-rail metadata."
  (if (and str
           (> (length str) 0)
           (string-suffix-p ":" (substring-no-properties str)))
      (let* ((last (1- (length str)))
             (url (get-text-property last 'bs-org-agenda-aux-url str))
             (kmap (get-text-property last 'keymap str))
             (follow (get-text-property last 'follow-link str))
             (mface (get-text-property last 'mouse-face str))
             (tip (get-text-property last 'help-echo str))
             (saved-tip
              (get-text-property last 'bs-org-agenda-help-echo str)))
        (concat str
                (apply
                 #'propertize
                 "\u2060"
                 'display ""
                 'face 'shadow
                 'bs-org-agenda-face 'shadow
                 'bs-org-agenda-aux t
                 (append
                  (when url (list 'bs-org-agenda-aux-url url))
                  (when kmap (list 'keymap kmap))
                  (when follow (list 'follow-link follow))
                  (when mface (list 'mouse-face mface))
                  (when tip (list 'help-echo tip))
                  (when saved-tip
                    (list 'bs-org-agenda-help-echo saved-tip))))))
    str))

(defun bs-org-agenda--fit-aux-meta (aux-str max-px)
  "Fit propertized metadata AUX-STR within MAX-PX pixels.
Preserve metadata, link, and `help-echo' text properties across
truncation and keep the trailing-colon guard intact."
  (let* ((len (length aux-str))
         (core (if (and (> len 0)
                        (eq (aref aux-str (1- len)) ?\u2060)
                        (equal (get-text-property
                                (1- len) 'display aux-str)
                               ""))
                   (substring aux-str 0 (1- len))
                 aux-str))
         (has-core (> (length core) 0))
         (url (and has-core
                   (get-text-property 0 'bs-org-agenda-aux-url core)))
         (tip (and has-core
                   (or (get-text-property
                        0 'bs-org-agenda-help-echo core)
                       (get-text-property 0 'help-echo core))))
         (fitted
          (if (or (not has-core)
                  (<= (bs-org-agenda--string-pixel-width core)
                      max-px))
              core
            (let* ((trunc (bs-org-agenda--truncate-to-px core max-px))
                   (full-tip (or tip (substring-no-properties core))))
              (add-text-properties
               0 (length trunc)
               (append
                (list 'face 'shadow
                      'bs-org-agenda-face 'shadow
                      'bs-org-agenda-aux t
                      'help-echo full-tip
                      'bs-org-agenda-help-echo full-tip)
                (when url
                  (list 'bs-org-agenda-aux-url url
                        'keymap bs-org-agenda--aux-link-map
                        'follow-link t
                        'mouse-face
                        bs-org-agenda--aux-link-mouse-face)))
               trunc)
              trunc))))
    (bs-org-agenda--guard-aux-colon fitted)))

(defun bs-org-agenda--inline-meta ()
  "Return right-rail delegate or location metadata for current entry."
  (when (derived-mode-p 'org-mode)
    (let* ((raw-who (org-entry-get (point) "DELEGATED_TO"))
           (raw-loc (org-entry-get (point) "LOCATION"))
           (who (and (stringp raw-who) (string-trim raw-who)))
           (loc (and (stringp raw-loc) (string-trim raw-loc)))
           (str
            (cond
             ((and who (not (string-empty-p who)))
              (let ((norm (replace-regexp-in-string
                           "[ \t\n\r]+" " " who)))
                (propertize (format "→ %s" norm)
                            'face 'shadow
                            'bs-org-agenda-face 'shadow
                            'bs-org-agenda-aux t)))
             ((and loc (not (string-empty-p loc)))
              (let* ((parsed (bs-org-agenda--parse-location loc))
                     (disp
                      (format "@ %s" (plist-get parsed :display)))
                     (url (plist-get parsed :url))
                     (raw (plist-get parsed :raw)))
                (if url
                    (let ((tip (if (equal raw url)
                                   (format "Click or RET: %s" url)
                                 (format "%s\nClick or RET: %s"
                                         raw url))))
                      (propertize
                       disp
                       'face 'shadow
                       'bs-org-agenda-face 'shadow
                       'bs-org-agenda-aux t
                       'bs-org-agenda-aux-url url
                       'keymap bs-org-agenda--aux-link-map
                       'follow-link t
                       'mouse-face bs-org-agenda--aux-link-mouse-face
                       'help-echo tip
                       'bs-org-agenda-help-echo tip))
                  (let ((tip (unless (equal disp (format "@ %s" raw))
                               (format "@ %s" raw))))
                    (apply
                     #'propertize
                     disp
                     'face 'shadow
                     'bs-org-agenda-face 'shadow
                     'bs-org-agenda-aux t
                     (when tip
                       (list 'help-echo tip
                             'bs-org-agenda-help-echo tip))))))))))
      (bs-org-agenda--guard-aux-colon str))))

;;;###autoload
(defun bs-org-agenda-format-date (date)
  "Format DATE as `  Weekday, DD Mon YYYY  ·  Today  ·  WNN'."
  (let* ((day-num (calendar-absolute-from-gregorian date))
         (today-p (= day-num (org-today)))
         (dow (calendar-day-of-week date))
         (time (encode-time (list 0 0 12
                                  (nth 1 date)
                                  (nth 0 date)
                                  (nth 2 date)
                                  nil -1 nil)))
         (base (format-time-string "  %A, %d %b %Y" time))
         (week-tag (when (or (= dow 1) today-p)
                     (format-time-string "W%V" time)))
         (suffix (cond
                  ((and today-p week-tag)
                   (format "  ·  Today  ·  %s" week-tag))
                  (today-p "  ·  Today")
                  (week-tag (format "  ·  %s" week-tag))
                  (t ""))))
    (concat base
            (if (string-empty-p suffix)
                ""
              (propertize suffix
                          'face 'shadow
                          'bs-org-agenda-face 'shadow)))))

(defun bs-org-agenda--habit-face-p (face)
  "Return non-nil if FACE contains an `org-habit-*' face."
  (or (and (symbolp face)
           (string-prefix-p "org-habit-" (symbol-name face)))
      (and (listp face)
           (seq-some
            (lambda (item)
              (and (symbolp item)
                   (string-prefix-p "org-habit-"
                                    (symbol-name item))))
            face))))

(defun bs-org-agenda--line-has-face-p (bol eol target-face)
  "Return non-nil if any character in [BOL, EOL) has TARGET-FACE."
  (let ((pos bol)
        (found nil))
    (while (and (< pos eol) (not found))
      (let ((face (get-text-property pos 'face)))
        (when (or (eq face target-face)
                  (and (listp face) (memq target-face face)))
          (setq found t)))
      (setq pos (1+ pos)))
    found))

(defun bs-org-agenda--find-tag-span (min-pos eol)
  "Return (GAP-BEG TAG-BEG TAG-END) for tags in [MIN-POS, EOL).
Stop scanning backward before `org-habit-*' space cells.  Return nil
when `org-agenda-remove-tags' is t."
  (unless (eq org-agenda-remove-tags t)
    (save-excursion
      (goto-char eol)
      (when (re-search-backward
             (concat "[ \t]\\(:\\(?:" org-tag-re "::?\\)+\\)[ \t]*$")
             min-pos t)
        (let ((tag-beg (match-beginning 1))
              (tag-end (match-end 1)))
          (unless (get-text-property tag-beg 'bs-org-agenda-aux)
            (goto-char tag-beg)
            (while (and (> (point) min-pos)
                        (memq (char-before) '(?\s ?\t))
                        (not (bs-org-agenda--habit-face-p
                              (get-text-property
                               (1- (point)) 'face))))
              (backward-char 1))
            (list (point) tag-beg tag-end)))))))

(defun bs-org-agenda--normalize-tag-colons (tag-beg tag-end)
  "Hide leading and trailing colons in [TAG-BEG, TAG-END) tag spans."
  (when (and tag-beg tag-end (> tag-end tag-beg))
    (let ((lb tag-beg)
          (rb tag-end))
      (while (and (< lb tag-end) (eq (char-after lb) ?:))
        (setq lb (1+ lb)))
      (while (and (> rb lb) (eq (char-before rb) ?:))
        (setq rb (1- rb)))
      (when (> lb tag-beg)
        (put-text-property tag-beg lb 'display ""))
      (when (< rb tag-end)
        (put-text-property rb tag-end 'display "")))))

(defconst bs-org-agenda--priority-re
  "\\(\\[#\\(?:[A-Z]\\|[0-9]+\\)\\]\\)\\(?: \\|$\\)"
  "Regexp matching an Org priority cookie at point or end of line.")

(defun bs-org-agenda--normalize-slot (slot-raw)
  "Trim SLOT-RAW, collapse spaces, and drop trailing colons."
  (let* ((collapsed
          (replace-regexp-in-string
           " \\( +\\)" "" (string-trim slot-raw) nil nil 1))
         (end (length collapsed)))
    (while (and (> end 0) (eq (aref collapsed (1- end)) ?:))
      (setq end (1- end)))
    (string-trim-right (substring collapsed 0 end))))

(defun bs-org-agenda--measure-columns ()
  "Measure widest normalized slot, tag, TODO, and priority widths."
  (let ((max-slot-px 0)
        (max-tag-px 0)
        (max-todo-px 0)
        (max-pri-px 0))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((bol (line-beginning-position))
              (eol (line-end-position)))
          (when (and (get-text-property bol 'org-marker)
                     (progn
                       (goto-char bol)
                       (search-forward "\u200b" eol t)))
            (let ((b-end (point)))
              (when (search-forward "\u200c" eol t)
                (let* ((c-beg (match-beginning 0))
                       (c-end (point))
                       (slot-raw (buffer-substring b-end c-beg))
                       (slot-trimmed
                        (bs-org-agenda--normalize-slot slot-raw)))
                  (setq max-slot-px
                        (max max-slot-px
                             (bs-org-agenda--string-pixel-width
                              slot-trimmed)))
                  (when-let* ((span (bs-org-agenda--find-tag-span
                                     bol eol)))
                    (let ((tb (nth 1 span))
                          (te (nth 2 span)))
                      (bs-org-agenda--normalize-tag-colons tb te)
                      (setq max-tag-px
                            (max max-tag-px
                                 (bs-org-agenda--string-pixel-width
                                  (buffer-substring tb te))))))
                  (goto-char c-end)
                  (let ((case-fold-search nil)
                        (todo-re
                         (get-text-property bol 'org-todo-regexp)))
                    (cond
                     ((and todo-re
                           (looking-at
                            (concat
                             " \\(" todo-re "\\)\\(?: \\|$\\)")))
                      (setq max-todo-px
                            (max max-todo-px
                                 (bs-org-agenda--string-pixel-width
                                  (buffer-substring
                                   (match-beginning 1)
                                   (match-end 1)))))
                      (goto-char (match-end 0))
                      (when (looking-at bs-org-agenda--priority-re)
                        (setq max-pri-px
                              (max max-pri-px
                                   (bs-org-agenda--string-pixel-width
                                    (buffer-substring
                                     (match-beginning 1)
                                     (match-end 1)))))))
                     ((looking-at
                       (concat " " bs-org-agenda--priority-re))
                      (setq max-pri-px
                            (max max-pri-px
                                 (bs-org-agenda--string-pixel-width
                                  (buffer-substring
                                   (match-beginning 1)
                                   (match-end 1)))))))))))))
        (forward-line 1)))
    (list :max-slot-px max-slot-px
          :max-tag-px max-tag-px
          :max-todo-px max-todo-px
          :max-pri-px max-pri-px)))

(defun bs-org-agenda--compute-layout (win)
  "Compute pixel-aligned column x-offsets for agenda window WIN."
  (let* ((cw (max 1 (frame-char-width (window-frame win))))
         (win-px (window-body-width win t))
         (margin-px (* bs-org-agenda-margin-cols cw))
         (gap-px (max 1 (round (* bs-org-agenda-column-gap cw))))
         (prefix-px (* bs-org-agenda-prefix-cols cw))
         (default-slot-px (string-pixel-width "01:30-02:15"))
         (already-finalized
          (and (> (point-max) (point-min))
               (text-property-any (point-min) (point-max)
                                  'bs-org-agenda-breathing-room t)))
         (current-measured (bs-org-agenda--measure-columns))
         (measured
          (if (and (or (buffer-narrowed-p) already-finalized)
                   bs-org-agenda--last-measured)
              (list :max-slot-px
                    (max (or (plist-get current-measured :max-slot-px)
                             0)
                         (or (plist-get bs-org-agenda--last-measured
                                        :max-slot-px)
                             0))
                    :max-tag-px
                    (max (plist-get current-measured :max-tag-px)
                         (plist-get bs-org-agenda--last-measured
                                    :max-tag-px))
                    :max-todo-px
                    (max (plist-get current-measured :max-todo-px)
                         (plist-get bs-org-agenda--last-measured
                                    :max-todo-px))
                    :max-pri-px
                    (max (plist-get current-measured :max-pri-px)
                         (plist-get bs-org-agenda--last-measured
                                    :max-pri-px)))
            (unless (or (buffer-narrowed-p) already-finalized)
              (setq-local bs-org-agenda--last-measured
                          current-measured))
            current-measured))
         (slot-max-px
          (max default-slot-px
               (* bs-org-agenda-slot-max-cols cw)
               (if (> bs-org-agenda-slot-max-cols 0)
                   (string-pixel-width
                    (make-string bs-org-agenda-slot-max-cols ?0))
                 0)))
         (slot-px
          (min slot-max-px
               (max default-slot-px
                    (or (plist-get measured :max-slot-px) 0))))
         (default-todo-px
          (if (and (facep 'org-modern-todo) (facep 'org-modern-label))
              (string-pixel-width
               (propertize " NEXT "
                           'face '(org-modern-todo org-modern-label)))
            (string-pixel-width "NEXT")))
         (default-pri-px
          (if (and (facep 'org-modern-priority)
                   (facep 'org-modern-label))
              (string-pixel-width
               (propertize " #A "
                           'face
                           '(org-modern-priority org-modern-label)))
            (string-pixel-width "[#A]")))
         (todo-px
          (max default-todo-px (plist-get measured :max-todo-px)))
         (pri-px
          (max default-pri-px (plist-get measured :max-pri-px)))
         (max-tag-px (plist-get measured :max-tag-px))
         (slot-min-x (+ margin-px prefix-px gap-px))
         (slot-right-x (+ slot-min-x slot-px))
         (todo-x (+ slot-right-x gap-px))
         (pri-x (+ todo-x todo-px gap-px))
         (title-x (+ pri-x pri-px gap-px))
         (right-edge-x (- win-px margin-px))
         (meta-right-x (if (> max-tag-px 0)
                           (- right-edge-x max-tag-px gap-px)
                         right-edge-x)))
    (list :cw cw
          :win-px win-px
          :margin-px margin-px
          :gap-px gap-px
          :slot-min-x slot-min-x
          :slot-right-x slot-right-x
          :todo-x todo-x
          :pri-x pri-x
          :title-x title-x
          :right-edge-x right-edge-x
          :meta-right-x meta-right-x)))

(defun bs-org-agenda--habit-face-kind (face)
  "Classify `org-habit' cell FACE into a semantic status symbol."
  (let ((names (mapcar (lambda (item)
                         (if (symbolp item)
                             (symbol-name item)
                           ""))
                       (if (listp face) face (list face)))))
    (cond
     ((seq-some (lambda (name) (string-match-p "overdue" name)) names)
      'overdue)
     ((seq-some (lambda (name) (string-match-p "alert" name)) names)
      'alert)
     ((seq-some (lambda (name) (string-match-p "future" name)) names)
      'future)
     (t 'other))))

(defun bs-org-agenda--habit-cell-date (str idx)
  "Extract ISO date `YYYY-MM-DD' from `help-echo' at IDX in STR."
  (let ((tip (get-text-property idx 'help-echo str)))
    (when (and (stringp tip)
               (string-match
                "\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)" tip))
      (match-string 1 tip))))

(defun bs-org-agenda--format-habit-tiles (habit-str)
  "Convert raw `org-habit' HABIT-STR to a borderless color ribbon."
  (let ((done-ch org-habit-completed-glyph)
        (today-ch org-habit-today-glyph)
        (today-str
         (format-time-string
          "%Y-%m-%d"
          (time-subtract nil (* 3600 org-extend-today-until))))
        (cells nil)
        (today-idx nil)
        (echo-today-idx nil)
        (cell-idx 0)
        (len (length habit-str)))
    (dotimes (idx len)
      (let ((face (get-text-property idx 'face habit-str)))
        (when (bs-org-agenda--habit-face-p face)
          (let ((ch (aref habit-str idx))
                (cdate
                 (bs-org-agenda--habit-cell-date habit-str idx)))
            (when (and (null today-idx) (eq ch today-ch))
              (setq today-idx cell-idx))
            (when (and (null echo-today-idx)
                       (eq ch done-ch)
                       cdate
                       (string= cdate today-str))
              (setq echo-today-idx cell-idx))
            (push (list cell-idx ch face cdate) cells)
            (setq cell-idx (1+ cell-idx))))))
    (when (null today-idx)
      (setq today-idx
            (or echo-today-idx
                (when (= cell-idx
                         (+ org-habit-preceding-days
                            org-habit-following-days))
                  org-habit-preceding-days))))
    (let ((tiles nil))
      (dolist (cell (nreverse cells))
        (let* ((cidx (nth 0 cell))
               (ch (nth 1 cell))
               (face (nth 2 cell))
               (cdate (nth 3 cell))
               (kind (bs-org-agenda--habit-face-kind face))
               (is-done (eq ch done-ch))
               (is-today (eq ch today-ch))
               (is-future
                (cond
                 (today-idx (> cidx today-idx))
                 (cdate (string> cdate today-str))
                 (t (eq kind 'future))))
               (tile-face
                (cond
                 (is-done 'bs-org-agenda-habit-done)
                 (is-today 'bs-org-agenda-habit-today)
                 (is-future 'bs-org-agenda-habit-future)
                 ((memq kind '(overdue alert))
                  'bs-org-agenda-habit-missed)
                 (t 'bs-org-agenda-habit-idle)))
               (tip (cond
                     (is-done "Completed")
                     (is-today "Today")
                     (is-future "Upcoming")
                     ((memq kind '(overdue alert)) "Missed")
                     (t "Not due"))))
          (push (propertize "  " 'face tile-face 'help-echo tip)
                tiles)))
      (apply #'concat (nreverse tiles)))))

(defconst bs-org-agenda--redo-properties
  '(org-redo-cmd
    org-series-redo-cmd
    org-series-cmd
    org-last-args
    org-lprops
    org-agenda-type
    day
    org-day-cnt)
  "Text properties read by `org-agenda-redo' at point.")

(defconst bs-org-agenda--visual-properties
  '(face
    font-lock-face
    display
    help-echo
    invisible
    keymap
    follow-link
    org-habit-p
    bs-org-agenda-aligned
    bs-org-agenda-aux
    bs-org-agenda-aux-url
    bs-org-agenda-face
    bs-org-agenda-help-echo
    bs-org-agenda-habit-p
    bs-org-agenda-habit-ribbon)
  "Visual properties preserved when restoring line metadata.")

(defun bs-org-agenda--build-habit-graph (marker)
  "Build a fresh `org-habit' consistency graph string for MARKER."
  (let ((buf (marker-buffer marker)))
    (when (and buf
               (buffer-live-p buf)
               (fboundp 'org-habit-parse-todo))
      (with-current-buffer buf
        (save-excursion
          (save-restriction
            (widen)
            (goto-char marker)
            (when (and (derived-mode-p 'org-mode)
                       (org-is-habit-p))
              (when-let* ((habit (ignore-errors
                                   (org-habit-parse-todo))))
                (let* ((now-time
                        (time-subtract
                         nil (* 3600 org-extend-today-until)))
                       (now-dec (decode-time now-time))
                       (noon
                        (encode-time
                         (list 0 0 12
                               (decoded-time-day now-dec)
                               (decoded-time-month now-dec)
                               (decoded-time-year now-dec)
                               nil -1 nil))))
                  (org-habit-build-graph
                   habit
                   (time-subtract
                    noon (days-to-time org-habit-preceding-days))
                   noon
                   (time-add
                    noon
                    (days-to-time org-habit-following-days))))))))))))

(defun bs-org-agenda--hide-habit-ribbon (type)
  "Hide an adjacent second-line habit ribbon with filter TYPE."
  (save-excursion
    (let ((eol (line-end-position)))
      (when (< (1+ eol) (point-max))
        (let ((next-bol (1+ eol)))
          (when (get-text-property
                 next-bol 'bs-org-agenda-habit-ribbon)
            (goto-char next-bol)
            (let ((inhibit-read-only t))
              (add-text-properties
               eol (line-end-position)
               (list 'invisible 'org-filtered
                     'org-filter-type type)))))))))

(defun bs-org-agenda--prune-buffer-ribbons ()
  "Delete orphaned habit ribbon lines in the current agenda buffer."
  (let ((inhibit-read-only t))
    (save-excursion
      (save-restriction
        (widen)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((bol (line-beginning-position))
                (eol (line-end-position))
                (deleted nil))
            (when (get-text-property bol 'bs-org-agenda-habit-ribbon)
              (let ((prev-bol
                     (when (> bol (point-min))
                       (save-excursion
                         (forward-line -1)
                         (line-beginning-position)))))
                (unless (and prev-bol
                             (get-text-property
                              prev-bol 'bs-org-agenda-habit-p))
                  (if (> bol (point-min))
                      (delete-region (1- bol) eol)
                    (delete-region bol (min (1+ eol) (point-max)))
                    (setq deleted t)))))
            (unless deleted
              (forward-line 1))))))))

(defun bs-org-agenda--prune-orphan-habit-ribbons (&rest _args)
  "Remove orphaned habit ribbons from all live agenda buffers."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (derived-mode-p 'org-agenda-mode)
          (save-restriction
            (widen)
            (when (text-property-any
                   (point-min) (point-max)
                   'bs-org-agenda-habit-ribbon t)
              (bs-org-agenda--prune-buffer-ribbons))))))))

(defun bs-org-agenda--sync-habit-ribbon-visibility ()
  "Prune orphaned ribbons and sync remaining ribbons with items."
  (bs-org-agenda--prune-buffer-ribbons)
  (save-excursion
    (goto-char (point-min))
    (while (not (eobp))
      (let ((bol (line-beginning-position)))
        (when (and (> bol (point-min))
                   (get-text-property
                    bol 'bs-org-agenda-habit-ribbon))
          (let* ((eol (line-end-position))
                 (prev-bol (save-excursion
                             (forward-line -1)
                             (line-beginning-position)))
                 (filtered-p
                  (eq (get-text-property prev-bol 'invisible)
                      'org-filtered))
                 (filter-type
                  (get-text-property prev-bol 'org-filter-type)))
            (if filtered-p
                (add-text-properties
                 (1- bol) eol
                 (list 'invisible 'org-filtered
                       'org-filter-type filter-type))
              (when (eq (get-text-property bol 'invisible)
                        'org-filtered)
                (remove-text-properties
                 (1- bol) eol
                 '(invisible nil org-filter-type nil)))))))
      (forward-line 1))))

(defun bs-org-agenda--extract-props (props &optional keys)
  "Filter plist PROPS for restoring rewritten agenda text.
When KEYS is non-nil, keep only KEYS.  Otherwise keep all properties
except `bs-org-agenda--visual-properties'."
  (let (result)
    (while props
      (let ((key (pop props))
            (val (pop props)))
        (when (if keys
                  (memq key keys)
                (not (memq key bs-org-agenda--visual-properties)))
          (push val result)
          (push key result))))
    result))

(defun bs-org-agenda--align-current-time-line (bol eol layout)
  "Render the current time NOW bar across [BOL, EOL) using LAYOUT."
  (let ((left-x (plist-get layout :margin-px))
        (slot-right-px (plist-get layout :slot-right-x))
        (title-x-px (plist-get layout :title-x))
        (right-edge-x (plist-get layout :right-edge-x)))
    (goto-char bol)
    (when (search-forward "\u200b" eol t)
      (let ((b-end (match-end 0)))
        (when (search-forward "\u200c" eol t)
          (let* ((c-beg (match-beginning 0))
                 (time-str
                  (string-trim
                   (buffer-substring-no-properties b-end c-beg)))
                 (face '(:inherit org-agenda-current-time
                                  :weight bold))
                 (dash-char ?━)
                 (dash (propertize (char-to-string dash-char)
                                   'face face))
                 (dash-px (max 1 (string-pixel-width dash)))
                 (time-part (propertize (concat " " time-str)
                                        'face face))
                 (time-px (string-pixel-width time-part))
                 (left-budget
                  (max 0 (- slot-right-px left-x time-px)))
                 (left-dashes
                  (make-string (max 1 (/ left-budget dash-px))
                               dash-char))
                 (now-label (propertize "NOW" 'face face))
                 (now-px (string-pixel-width now-label))
                 (sp-px
                  (string-pixel-width (propertize " " 'face face)))
                 (mid-budget
                  (max 0 (- title-x-px slot-right-px (* 2 sp-px))))
                 (mid-dashes
                  (make-string (max 1 (/ mid-budget dash-px))
                               dash-char))
                 (right-start-x (+ title-x-px now-px sp-px))
                 (right-budget (max 0 (- right-edge-x right-start-x)))
                 (right-dashes
                  (make-string (max 1 (/ right-budget dash-px))
                               dash-char))
                 (time-start-x
                  (max left-x
                       (- slot-right-px
                          (string-pixel-width
                           (propertize time-str 'face face)))))
                 (props (bs-org-agenda--extract-props
                         (text-properties-at bol))))
            (delete-region bol eol)
            (goto-char bol)
            (insert "  "
                    (propertize left-dashes 'face face)
                    (propertize " " 'display
                                `(space :align-to (,time-start-x)))
                    (propertize time-str 'face face)
                    (propertize " " 'face face)
                    (propertize mid-dashes 'face face)
                    (propertize " " 'display
                                `(space :align-to (,title-x-px)))
                    now-label
                    (propertize " " 'face face)
                    (propertize right-dashes 'face face))
            (when props
              (add-text-properties
               bol (line-end-position) props))))))))

(defun bs-org-agenda--align-grid-line (bol eol layout)
  "Align an ordinary hourly `org-time-grid' line in [BOL, EOL).
LAYOUT provides the pixel column offsets."
  (let ((slot-min-px (plist-get layout :slot-min-x))
        (slot-right-px (plist-get layout :slot-right-x))
        (title-x-px (plist-get layout :title-x))
        (props (bs-org-agenda--extract-props
                (text-properties-at bol))))
    (goto-char bol)
    (when (search-forward "\u200b" eol t)
      (let ((b-beg (match-beginning 0))
            (b-end (match-end 0)))
        (unless (get-text-property b-beg 'bs-org-agenda-aligned)
          (when (search-forward "\u200c" eol t)
            (let* ((c-beg (match-beginning 0))
                   (c-end (match-end 0))
                   (time-str
                    (string-trim
                     (buffer-substring-no-properties b-end c-beg)))
                   (t-px (string-pixel-width
                          (propertize time-str 'face 'org-time-grid)))
                   (align-x (max slot-min-px (- slot-right-px t-px))))
              (delete-region b-end c-beg)
              (goto-char b-end)
              (insert " " (propertize time-str 'face 'org-time-grid))
              (setq c-beg (point)
                    c-end (1+ c-beg)
                    eol (line-end-position))
              (put-text-property b-beg (1+ b-end) 'display
                                 `(space :align-to (,align-x)))
              (put-text-property b-beg b-end 'bs-org-agenda-aligned t)
              (put-text-property c-beg (min (1+ c-end) eol) 'display
                                 `(space :align-to (,title-x-px)))
              (when props
                (add-text-properties bol eol props)))))))))

(defun bs-org-agenda--realign-tags-on-line (bol eol layout)
  "Re-align right-rail tags on already-aligned line [BOL, EOL).
LAYOUT supplies pixel column offsets."
  (when-let* ((span (bs-org-agenda--find-tag-span bol eol)))
    (let* ((g-beg (nth 0 span))
           (t-beg (nth 1 span))
           (t-end (nth 2 span))
           (cw (plist-get layout :cw))
           (gap-px (plist-get layout :gap-px))
           (title-x-px (plist-get layout :title-x))
           (right-edge-x (plist-get layout :right-edge-x))
           (line-props (bs-org-agenda--extract-props
                        (text-properties-at bol)))
           (filtered-p
            (eq (get-text-property bol 'invisible) 'org-filtered))
           (filter-type (get-text-property bol 'org-filter-type)))
      (bs-org-agenda--normalize-tag-colons t-beg t-end)
      (let* ((t-px (bs-org-agenda--string-pixel-width
                    (buffer-substring t-beg t-end)))
             (pre-px (bs-org-agenda--string-pixel-width
                      (buffer-substring bol g-beg)))
             (align-x
              (max (+ title-x-px cw)
                   (+ pre-px gap-px)
                   (- right-edge-x t-px))))
        (delete-region g-beg t-beg)
        (goto-char g-beg)
        (insert (propertize " " 'display
                            `(space :align-to (,align-x))))
        (when line-props
          (add-text-properties g-beg (1+ g-beg) line-props))
        (when filtered-p
          (add-text-properties
           g-beg (1+ g-beg)
           (list 'invisible 'org-filtered
                 'org-filter-type filter-type)))))))

(defun bs-org-agenda--align-item-line (bol eol marker layout)
  "Align an agenda item line in [BOL, EOL) for MARKER using LAYOUT."
  (let* ((cw (plist-get layout :cw))
         (gap-px (plist-get layout :gap-px))
         (slot-min-px (plist-get layout :slot-min-x))
         (slot-right-px (plist-get layout :slot-right-x))
         (todo-x-px (plist-get layout :todo-x))
         (pri-x-px (plist-get layout :pri-x))
         (title-x-px (plist-get layout :title-x))
         (meta-right-x (plist-get layout :meta-right-x))
         (right-edge-x (plist-get layout :right-edge-x))
         (type (get-text-property bol 'type))
         (is-habit
          (or (get-text-property bol 'org-habit-p)
              (get-text-property bol 'bs-org-agenda-habit-p)))
         (filtered-p
          (eq (get-text-property bol 'invisible) 'org-filtered))
         (filter-type (get-text-property bol 'org-filter-type))
         (raw-props (text-properties-at bol))
         (line-props (bs-org-agenda--extract-props raw-props))
         (redo-props (bs-org-agenda--extract-props
                      raw-props bs-org-agenda--redo-properties))
         (marker-buf (marker-buffer marker))
         (title-beg nil)
         (align-b-beg nil)
         (align-b-end nil)
         (meta-str (when marker-buf
                     (with-current-buffer marker-buf
                       (save-excursion
                         (save-restriction
                           (widen)
                           (goto-char marker)
                           (bs-org-agenda--inline-meta)))))))
    (goto-char bol)
    (when (search-forward "\u200b" eol t)
      (let ((b-beg (match-beginning 0))
            (b-end (match-end 0)))
        (if (get-text-property b-beg 'bs-org-agenda-aligned)
            (bs-org-agenda--realign-tags-on-line bol eol layout)
          (setq align-b-beg b-beg
                align-b-end b-end)
          (goto-char b-end)
          (when (search-forward "\u200c" eol t)
            (let* ((c-beg (match-beginning 0))
                   (c-end (match-end 0))
                   (slot-raw (buffer-substring b-end c-beg))
                   (slot-trimmed
                    (bs-org-agenda--normalize-slot slot-raw))
                   (slot-str
                    (if (and marker-buf
                             (string-empty-p slot-trimmed)
                             (member type '("timestamp"
                                            "scheduled"
                                            "deadline"
                                            "past-scheduled"
                                            "upcoming-deadline"
                                            "habit"
                                            "block"
                                            "sexp")))
                        (with-current-buffer marker-buf
                          (save-excursion
                            (save-restriction
                              (widen)
                              (goto-char marker)
                              (bs-org-agenda-day-slot))))
                      slot-trimmed)))
              (let* ((slot-budget (- slot-right-px slot-min-px))
                     (raw-s-px
                      (bs-org-agenda--string-pixel-width slot-str)))
                (when (> raw-s-px slot-budget)
                  (let ((trunc (bs-org-agenda--truncate-to-px
                                slot-str slot-budget)))
                    (put-text-property
                     0 (length trunc) 'help-echo
                     (substring-no-properties slot-str) trunc)
                    (setq slot-str trunc))))
              (delete-region b-end c-beg)
              (goto-char b-end)
              (insert " " slot-str)
              (setq c-beg (point)
                    c-end (1+ c-beg)
                    eol (line-end-position))
              (let* ((s-px
                      (bs-org-agenda--string-pixel-width slot-str))
                     (slot-align-x
                      (max slot-min-px (- slot-right-px s-px))))
                (put-text-property
                 b-beg (1+ b-end) 'display
                 `(space :align-to (,slot-align-x))))
              (goto-char c-end)
              (let ((case-fold-search nil)
                    (todo-re
                     (get-text-property bol 'org-todo-regexp)))
                (cond
                 ((and todo-re
                       (looking-at
                        (concat " \\(?:" todo-re "\\)\\(?: \\|$\\)")))
                  (let* ((after-todo (match-end 0))
                         (has-space
                          (and (> after-todo (1+ c-end))
                               (eq (char-before after-todo) ?\s))))
                    (put-text-property
                     c-beg (1+ c-end) 'display
                     `(space :align-to (,todo-x-px)))
                    (goto-char after-todo)
                    (if (and has-space
                             (looking-at bs-org-agenda--priority-re))
                        (let* ((after-pri (match-end 0))
                               (pri-space
                                (and (> after-pri after-todo)
                                     (eq (char-before after-pri)
                                         ?\s))))
                          (put-text-property
                           (1- after-todo) after-todo 'display
                           `(space :align-to (,pri-x-px)))
                          (when pri-space
                            (put-text-property
                             (1- after-pri) after-pri 'display
                             `(space :align-to (,title-x-px))))
                          (setq title-beg after-pri
                                eol (line-end-position)))
                      (when has-space
                        (put-text-property
                         (1- after-todo) after-todo 'display
                         `(space :align-to (,title-x-px))))
                      (setq title-beg after-todo
                            eol (line-end-position)))))
                 ((looking-at (concat " " bs-org-agenda--priority-re))
                  (let* ((after-pri (match-end 0))
                         (pri-space
                          (and (> after-pri (1+ c-end))
                               (eq (char-before after-pri) ?\s))))
                    (put-text-property
                     c-beg (1+ c-end) 'display
                     `(space :align-to (,pri-x-px)))
                    (when pri-space
                      (put-text-property
                       (1- after-pri) after-pri 'display
                       `(space :align-to (,title-x-px))))
                    (setq title-beg after-pri
                          eol (line-end-position))))
                 (t
                  (put-text-property
                   c-beg (min (1+ c-end) eol) 'display
                   `(space :align-to (,title-x-px)))
                  (setq title-beg (min (1+ c-end) eol))))))))))

    (when title-beg
      (let* ((tag-min (max bol (1- title-beg)))
             (span (bs-org-agenda--find-tag-span tag-min eol))
             (gap-beg (nth 0 span))
             (tag-beg (nth 1 span))
             (tag-end (nth 2 span))
             (tag-px (if span
                         (progn
                           (bs-org-agenda--normalize-tag-colons
                            tag-beg tag-end)
                           (bs-org-agenda--string-pixel-width
                            (buffer-substring tag-beg tag-end)))
                       0))
             (habit-span
              (let ((pos title-beg)
                    (limit (max title-beg (or gap-beg eol)))
                    hb he)
                (while (< pos limit)
                  (when (bs-org-agenda--habit-face-p
                         (get-text-property pos 'face))
                    (unless hb (setq hb pos))
                    (setq he (1+ pos)))
                  (setq pos (1+ pos)))
                (and hb he (list hb he))))
             (habit-beg (nth 0 habit-span))
             (habit-end (nth 1 habit-span))
             (habit-str
              (or (and habit-span
                       (buffer-substring habit-beg habit-end))
                  (and is-habit
                       (bs-org-agenda--build-habit-graph marker))))
             (aux-str meta-str)
             (aux-px (if aux-str
                         (bs-org-agenda--string-pixel-width aux-str)
                       0))
             (body-end (max title-beg (or habit-beg gap-beg eol))))
        (save-excursion
          (goto-char body-end)
          (skip-chars-backward " \t" title-beg)
          (setq body-end (point)))
        (when habit-span
          (delete-region body-end (or gap-beg eol))
          (when (and span (= gap-beg tag-beg))
            (goto-char body-end)
            (insert " "))
          (setq eol (line-end-position)))
        (let* ((body-str (buffer-substring title-beg body-end))
               (body-raw-px
                (bs-org-agenda--string-pixel-width body-str))
               (total-avail (max 0 (- meta-right-x title-x-px)))
               (col-px (max cw (string-pixel-width "0")))
               (meta-max-px
                (if (> bs-org-agenda-meta-max-cols 0)
                    (max (* bs-org-agenda-meta-max-cols col-px)
                         (string-pixel-width
                          (make-string bs-org-agenda-meta-max-cols
                                       ?0)))
                  0)))
          (when aux-str
            (if (<= meta-max-px 0)
                (setq aux-str nil
                      aux-px 0)
              (let* ((min-title-px
                      (min body-raw-px
                           (max (* 20 col-px)
                                (floor (* 0.55 total-avail)))))
                     (reserve-px (max cw (+ min-title-px gap-px)))
                     (aux-avail (- total-avail reserve-px))
                     (aux-budget (min meta-max-px aux-avail))
                     (min-aux-px
                      (min aux-px meta-max-px (* 6 col-px))))
                (if (< aux-budget min-aux-px)
                    (setq aux-str nil
                          aux-px 0)
                  (let* ((orig-plain
                          (substring-no-properties aux-str))
                         (fitted (bs-org-agenda--fit-aux-meta
                                  aux-str aux-budget))
                         (fit-px (bs-org-agenda--string-pixel-width
                                  fitted))
                         (fit-plain
                          (substring-no-properties fitted)))
                    (if (or (> fit-px aux-budget)
                            (and (not (string-match-p
                                       "\\`[@→]?…\u2060?\\'"
                                       orig-plain))
                                 (string-match-p
                                  "\\`[@→]?…\u2060?\\'"
                                  fit-plain)))
                        (setq aux-str nil
                              aux-px 0)
                      (setq aux-str fitted
                            aux-px fit-px)))))))
          (let* ((aux-start-x (and aux-str (- meta-right-x aux-px)))
                 (tag-start-x (and span (- right-edge-x tag-px)))
                 (content-limit-x
                  (cond
                   (aux-start-x (- aux-start-x gap-px))
                   (tag-start-x (- tag-start-x gap-px))
                   (t right-edge-x)))
                 (max-body-px
                  (max (* 12 col-px) (- content-limit-x title-x-px))))
            (when (> body-raw-px max-body-px)
              (let ((trunc (bs-org-agenda--truncate-to-px
                            body-str max-body-px)))
                (put-text-property 0 (length trunc) 'help-echo
                                   (substring-no-properties body-str)
                                   trunc)
                (delete-region title-beg body-end)
                (goto-char title-beg)
                (insert trunc)
                (setq eol (line-end-position)
                      body-end (point))))))
        (let ((tag-search-start (max bol (1- body-end))))
          (when aux-str
            (let* ((span-a (and span
                                (bs-org-agenda--find-tag-span
                                 (max bol (1- body-end)) eol)))
                   (empty-before-tag
                    (and span-a (< (nth 0 span-a) body-end)))
                   (limit-a (if span-a
                                (max body-end (nth 0 span-a))
                              eol))
                   (body-end-px
                    (bs-org-agenda--string-pixel-width
                     (buffer-substring bol body-end)))
                   (aux-align-x
                    (max (+ title-x-px cw)
                         (+ body-end-px gap-px)
                         (- meta-right-x aux-px))))
              (delete-region body-end limit-a)
              (goto-char body-end)
              (insert (propertize " " 'display
                                  `(space :align-to (,aux-align-x)))
                      aux-str)
              (setq tag-search-start (point))
              (when empty-before-tag
                (insert " "))
              (setq eol (line-end-position))))
          (when-let* ((span2
                       (and span
                            (bs-org-agenda--find-tag-span
                             tag-search-start eol))))
            (let* ((g-beg (nth 0 span2))
                   (t-beg (nth 1 span2))
                   (t-end (nth 2 span2))
                   (t-px (bs-org-agenda--string-pixel-width
                          (buffer-substring t-beg t-end)))
                   (pre-px (bs-org-agenda--string-pixel-width
                            (buffer-substring bol g-beg)))
                   (align-x
                    (max (+ title-x-px cw)
                         (+ pre-px gap-px)
                         (- right-edge-x t-px))))
              (delete-region g-beg t-beg)
              (goto-char g-beg)
              (insert (propertize " " 'display
                                  `(space :align-to (,align-x))))
              (setq eol (line-end-position)))))
        (when line-props
          (add-text-properties bol eol line-props))
        (bs-org-agenda--restore-aux-properties bol eol)
        (remove-text-properties
         bol eol '(org-habit-p nil bs-org-agenda-habit-p nil))
        (when habit-str
          (put-text-property bol eol 'bs-org-agenda-habit-p t))
        (when align-b-beg
          (put-text-property
           align-b-beg align-b-end 'bs-org-agenda-aligned t))
        (when filtered-p
          (add-text-properties
           bol eol (list 'invisible 'org-filtered
                         'org-filter-type filter-type)))
        ;; Remove any stale second-line habit ribbon right below this
        ;; item (e.g. during narrowed `org-agenda-change-all-lines').
        (save-restriction
          (widen)
          (when (< eol (point-max))
            (let ((next-bol (1+ eol)))
              (when (and (< next-bol (point-max))
                         (get-text-property
                          next-bol 'bs-org-agenda-habit-ribbon))
                (let ((next-eol
                       (save-excursion
                         (goto-char next-bol)
                         (line-end-position))))
                  (delete-region eol next-eol))))))
        (when habit-str
          (goto-char eol)
          (let ((rib-start (1+ (point))))
            (insert "\n"
                    (propertize " " 'display
                                `(space :align-to (,title-x-px)))
                    (bs-org-agenda--format-habit-tiles habit-str))
            (when redo-props
              (add-text-properties
               eol (line-end-position) redo-props))
            (add-text-properties
             rib-start (line-end-position)
             '(bs-org-agenda-habit-ribbon t type "habit-ribbon"))
            (when filtered-p
              (add-text-properties
               eol (line-end-position)
               (list 'invisible 'org-filtered
                     'org-filter-type filter-type))))
          (goto-char (line-beginning-position)))))))

(defun bs-org-agenda--align-current-line (layout)
  "Align the current agenda line using pixel metrics in LAYOUT."
  (let ((bol (line-beginning-position))
        (eol (line-end-position))
        (marker (get-text-property (line-beginning-position)
                                   'org-marker)))
    (cond
     (marker
      (bs-org-agenda--align-item-line bol eol marker layout))
     ((and (get-text-property bol 'time-of-day)
           (bs-org-agenda--line-has-face-p
            bol eol 'org-agenda-current-time))
      (bs-org-agenda--align-current-time-line bol eol layout))
     ((get-text-property bol 'time-of-day)
      (bs-org-agenda--align-grid-line bol eol layout)))))

(defun bs-org-agenda--add-breathing-room (win-px cw margin-px)
  "Add vertical spacing between days, major blocks, and subgroups.
WIN-PX, CW, and MARGIN-PX determine the hairline rule width."
  (let* ((right-edge-x (- win-px margin-px))
         (left-x (* 2 cw))
         (rule-face 'shadow)
         (dash-px (max 1 (string-pixel-width
                          (propertize "─" 'face rule-face))))
         (rule-str
          (propertize
           (make-string
            (max 1 (/ (- right-edge-x left-x) dash-px)) ?─)
           'face rule-face))
         (seen-date nil)
         (seen-block nil)
         (in-header nil)
         (seen-group-in-block nil))
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let* ((bol (line-beginning-position))
               (face (get-text-property bol 'face))
               (is-structure-face
                (or (eq face 'org-agenda-structure)
                    (and (listp face)
                         (memq 'org-agenda-structure face))))
               (is-date
                (and (get-text-property bol 'org-date-line)
                     (not is-structure-face)
                     (not (get-text-property
                           bol 'org-agenda-structural-header))))
               (is-group
                (or (eq face 'org-super-agenda-header)
                    (and (listp face)
                         (memq 'org-super-agenda-header face))))
               (is-header
                (and (not is-date)
                     (not is-group)
                     (not (get-text-property bol 'org-marker))
                     (not (get-text-property bol 'time-of-day))
                     (not (looking-at-p "^[ \t]*$"))
                     (or (= bol (point-min))
                         is-structure-face))))
          (cond
           (is-date
            (setq seen-block t
                  in-header nil
                  seen-group-in-block nil)
            (if seen-date
                (let ((redo-props
                       (bs-org-agenda--extract-props
                        (text-properties-at bol)
                        bs-org-agenda--redo-properties)))
                  (goto-char bol)
                  (insert "\n")
                  (when redo-props
                    (add-text-properties bol (1+ bol) redo-props)))
              (setq seen-date t)))
           (is-group
            (setq seen-block t
                  in-header nil)
            (goto-char bol)
            (let* ((props (text-properties-at bol))
                   (redo-props
                    (bs-org-agenda--extract-props
                     props bs-org-agenda--redo-properties)))
              (when (looking-at "^[ \t]+")
                (delete-region bol (match-end 0)))
              (insert "  ")
              (set-text-properties bol (+ bol 2) props)
              (if seen-group-in-block
                  (let ((prev-blank
                         (and (> (line-beginning-position)
                                 (point-min))
                              (save-excursion
                                (forward-line -1)
                                (and
                                 (not
                                  (get-text-property
                                   (line-beginning-position)
                                   'bs-org-agenda-habit-ribbon))
                                 (looking-at-p "^[ \t]*$"))))))
                    (unless prev-blank
                      (goto-char (line-beginning-position))
                      (let ((ins-beg (point)))
                        (insert "\n")
                        (when redo-props
                          (add-text-properties
                           ins-beg (point) redo-props)))))
                (setq seen-group-in-block t))))
           (is-header
            (setq seen-group-in-block nil
                  seen-date nil)
            (goto-char bol)
            (let* ((hdr-props (text-properties-at bol))
                   (redo-props
                    (bs-org-agenda--extract-props
                     hdr-props bs-org-agenda--redo-properties)))
              (unless (looking-at-p "  ")
                ;; Preserve `point-min' properties such as
                ;; `org-series-redo-cmd' so native span switches work.
                (insert "  ")
                (set-text-properties bol (+ bol 2) hdr-props))
              (if (and seen-block
                       (or (not in-header)
                           (get-text-property
                            bol 'org-agenda-structural-header)))
                  (progn
                    (goto-char (line-beginning-position))
                    (let ((hdr-bol (point)))
                      (while
                          (and
                           (> (point) (point-min))
                           (save-excursion
                             (forward-line -1)
                             (and
                              (not
                               (get-text-property
                                (line-beginning-position)
                                'bs-org-agenda-habit-ribbon))
                              (looking-at-p "^[ \t]*$"))))
                        (forward-line -1))
                      (delete-region (point) hdr-bol)
                      (let ((sep-start (point)))
                        (insert "\n  " rule-str "\n\n")
                        (put-text-property
                         sep-start (point)
                         'bs-org-agenda-block-separator t)
                        (when redo-props
                          (add-text-properties
                           sep-start (point) redo-props)))))
                (setq seen-block t))
              (setq in-header t)))
           ((or (get-text-property bol 'org-marker)
                (get-text-property bol 'time-of-day))
            (setq seen-block t
                  in-header nil))
           (t
            (setq in-header nil))))
        (forward-line 1)))))

(defun bs-org-agenda--restore-saved-faces (beg end)
  "Apply saved `bs-org-agenda-face' spans to `face' in [BEG, END)."
  (let ((pos beg))
    (while (< pos end)
      (let ((next (or (next-single-property-change
                       pos 'bs-org-agenda-face nil end)
                      end))
            (saved (get-text-property pos 'bs-org-agenda-face)))
        (when saved
          (put-text-property pos next 'face saved))
        (setq pos next)))))

(defun bs-org-agenda--restore-aux-properties (beg end)
  "Restore aux link and tooltip properties in [BEG, END).
Repairs `keymap', `follow-link', `mouse-face', `help-echo', and
`org-link' invisibility if function `org-activate-links' ran over
already aligned metadata during re-finalization."
  (let ((pos beg))
    (while (< pos end)
      (let ((next (or (next-single-property-change
                       pos 'bs-org-agenda-aux nil end)
                      end)))
        (when (get-text-property pos 'bs-org-agenda-aux)
          (remove-text-properties
           pos next '(htmlize-link nil font-lock-multiline nil))
          (let ((p pos))
            (while (< p next)
              (let ((inext (or (next-single-property-change
                                p 'invisible nil next)
                               next)))
                (when (eq (get-text-property p 'invisible) 'org-link)
                  (remove-text-properties p inext '(invisible nil)))
                (setq p inext))))
          (let ((p pos))
            (while (< p next)
              (let* ((u-next (or (next-single-property-change
                                  p 'bs-org-agenda-aux-url nil next)
                                 next))
                     (t-next (or (next-single-property-change
                                  p 'bs-org-agenda-help-echo nil next)
                                 next))
                     (s-next (min u-next t-next))
                     (url (get-text-property
                           p 'bs-org-agenda-aux-url))
                     (tip (get-text-property
                           p 'bs-org-agenda-help-echo)))
                (if url
                    (add-text-properties
                     p s-next
                     (append
                      (list 'keymap bs-org-agenda--aux-link-map
                            'follow-link t
                            'mouse-face
                            bs-org-agenda--aux-link-mouse-face)
                      (when tip (list 'help-echo tip))))
                  (let ((row-mface
                         (save-excursion
                           (goto-char p)
                           (get-text-property
                            (line-beginning-position) 'mouse-face))))
                    (remove-text-properties
                     p s-next '(keymap nil follow-link nil))
                    (if row-mface
                        (put-text-property
                         p s-next 'mouse-face row-mface)
                      (remove-text-properties
                       p s-next '(mouse-face nil)))
                    (if tip
                        (put-text-property p s-next 'help-echo tip)
                      (remove-text-properties
                       p s-next '(help-echo nil)))))
                (setq p s-next)))))
        (setq pos next)))))

(defun bs-org-agenda--align-hook-active-p ()
  "Return non-nil if `bs-org-agenda-align-columns' is active."
  (let ((val org-agenda-finalize-hook))
    (or (eq val #'bs-org-agenda-align-columns)
        (and (listp val)
             (or (memq #'bs-org-agenda-align-columns val)
                 (and (memq t val)
                      (let ((def (default-value
                                  'org-agenda-finalize-hook)))
                        (or (eq def #'bs-org-agenda-align-columns)
                            (and (listp def)
                                 (memq #'bs-org-agenda-align-columns
                                       def))))))))))

(defun bs-org-agenda--suppress-inline-habits (orig-fn &optional line)
  "Skip inline `org-habit' splicing on aligned rows; run ORIG-FN.
LINE is forwarded to `org-habit-insert-consistency-graphs'.  Rows
without U+200B/U+200C sentinels keep native inline graphs."
  (if (not (bs-org-agenda--align-hook-active-p))
      (funcall orig-fn line)
    (let ((inhibit-read-only t)
          (saved nil))
      (save-excursion
        (goto-char (if line (line-beginning-position) (point-min)))
        (while (not (eobp))
          (let* ((bol (line-beginning-position))
                 (eol (line-end-position))
                 (habit (get-text-property bol 'org-habit-p)))
            (when (and habit
                       (progn
                         (goto-char bol)
                         (search-forward "\u200b" eol t))
                       (search-forward "\u200c" eol t))
              (push (list (copy-marker bol)
                          (copy-marker eol)
                          habit)
                    saved)
              (remove-text-properties bol eol '(org-habit-p nil))))
          (forward-line 1)))
      (unwind-protect
          (funcall orig-fn line)
        (dolist (entry saved)
          (let ((beg (nth 0 entry))
                (end (nth 1 entry))
                (habit (nth 2 entry)))
            (when (and (marker-buffer beg)
                       (marker-buffer end)
                       (< beg end))
              (put-text-property beg end 'org-habit-p habit))
            (set-marker beg nil)
            (set-marker end nil)))))))

(defun bs-org-agenda--preserve-block-separators (&rest _)
  "Keep `bs-org-agenda-block-separator' spans visible after hiding."
  (when (text-property-any (point-min) (point-max)
                           'bs-org-agenda-block-separator t)
    (let ((inhibit-read-only t)
          (pos (point-min))
          (limit (point-max)))
      (while (< pos limit)
        (let ((beg (text-property-any
                    pos limit 'bs-org-agenda-block-separator t)))
          (if (null beg)
              (setq pos limit)
            (let ((end (or (next-single-property-change
                            beg 'bs-org-agenda-block-separator
                            nil limit)
                           limit)))
              (let ((sep-hit
                     (text-property-any
                      beg end 'org-filter-type
                      'org-super-agenda-filtered))
                    (prev-hit
                     (and (> beg (point-min))
                          (eq (char-after (1- beg)) ?\n)
                          (eq (get-text-property
                               (1- beg) 'org-filter-type)
                              'org-super-agenda-filtered))))
                (when sep-hit
                  (remove-text-properties
                   beg end '(invisible nil org-filter-type nil)))
                (when (or sep-hit prev-hit)
                  (let ((p (1- beg)))
                    (while (and (>= p (point-min)) (invisible-p p))
                      (setq p (1- p)))
                    (when (and (>= p (point-min))
                               (not (eq (char-after p) ?\n)))
                      (let ((nl
                             (cond
                              (prev-hit (1- beg))
                              ((and (< (1+ p) beg)
                                    (eq (char-after (1+ p)) ?\n)
                                    (eq (get-text-property
                                         (1+ p) 'org-filter-type)
                                        'org-super-agenda-filtered))
                               (1+ p)))))
                        (when nl
                          (remove-text-properties
                           nl (1+ nl)
                           '(invisible nil org-filter-type nil))))))))
              (setq pos end))))))))

(defun bs-org-agenda--install-advices ()
  "Install `org-agenda' advice required by `bs-org-agenda'."
  (unless (advice-member-p #'bs-org-agenda--suppress-inline-habits
                           'org-habit-insert-consistency-graphs)
    (advice-add 'org-habit-insert-consistency-graphs
                :around #'bs-org-agenda--suppress-inline-habits))
  (unless (advice-member-p #'bs-org-agenda--hide-habit-ribbon
                           'org-agenda-filter-hide-line)
    (advice-add 'org-agenda-filter-hide-line
                :after #'bs-org-agenda--hide-habit-ribbon))
  (unless (advice-member-p #'bs-org-agenda--prune-orphan-habit-ribbons
                           'org-remove-subtree-entries-from-agenda)
    (advice-add 'org-remove-subtree-entries-from-agenda
                :after #'bs-org-agenda--prune-orphan-habit-ribbons))
  (unless (advice-member-p #'bs-org-agenda--preserve-block-separators
                           'org-super-agenda--hide-or-show-groups)
    (advice-add 'org-super-agenda--hide-or-show-groups
                :after #'bs-org-agenda--preserve-block-separators)))

;;;###autoload
(defun bs-org-agenda-align-columns ()
  "Align `*Org Agenda*' rows on the grid and add breathing room."
  (bs-org-agenda--install-advices)
  (setq-local truncate-lines t
              line-spacing bs-org-agenda-line-spacing)
  (let* ((inhibit-read-only t)
         (narrowed (buffer-narrowed-p))
         (breathing-done
          (and (> (point-max) (point-min))
               (text-property-any (point-min) (point-max)
                                  'bs-org-agenda-breathing-room t)))
         (win (or (get-buffer-window (current-buffer) t)
                  (selected-window))))
    (bs-org-agenda--restore-saved-faces (point-min) (point-max))
    (bs-org-agenda--restore-aux-properties (point-min) (point-max))
    (let ((layout (bs-org-agenda--compute-layout win)))
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (bs-org-agenda--align-current-line layout)
          (forward-line 1)))
      (unless (or narrowed breathing-done)
        (bs-org-agenda--add-breathing-room
         (plist-get layout :win-px)
         (plist-get layout :cw)
         (plist-get layout :margin-px))
        (when (> (point-max) (point-min))
          (put-text-property (point-min) (point-max)
                             'bs-org-agenda-breathing-room t))
        (when (and (bound-and-true-p org-super-agenda-mode)
                   (bound-and-true-p
                    org-super-agenda-hide-empty-groups)
                   (fboundp 'org-super-agenda--hide-or-show-groups))
          (save-excursion
            (org-super-agenda--hide-or-show-groups))))
      (bs-org-agenda--sync-habit-ribbon-visibility)
      (dolist (w (get-buffer-window-list (current-buffer) 'nomini t))
        (bs-org-agenda--apply-window-height w)))))

;;;###autoload
(defun bs-org-agenda-setup ()
  "Enable `bs-org-agenda' hooks, advice, and display rule.
Add `bs-org-agenda-align-columns' to `org-agenda-finalize-hook',
install the supporting advice, and sync the managed
`display-buffer-alist' entry from
`bs-org-agenda-display-buffer-action' idempotently."
  (interactive)
  (setq bs-org-agenda--setup-done t)
  (bs-org-agenda--install-advices)
  (bs-org-agenda--sync-display-buffer-alist
   (default-value 'bs-org-agenda-display-buffer-action))
  (add-hook 'org-agenda-finalize-hook #'bs-org-agenda-align-columns))

(defun bs-org-agenda--active-span ()
  "Return the active agenda span from `org-agenda-buffer'."
  (or (and (boundp 'org-agenda-buffer)
           (buffer-live-p org-agenda-buffer)
           (buffer-local-value 'org-agenda-current-span
                               org-agenda-buffer))
      org-agenda-current-span
      org-agenda-span))

;;;###autoload
(defun bs-org-agenda-skip-schedule ()
  "Span-aware skip function for the Schedule agenda block."
  (let* ((gtd (org-entry-get (point) "ORG_GTD"))
         (ts (org-entry-get (point) "ORG_GTD_TIMESTAMP"))
         (has-deadline (org-entry-get (point) "DEADLINE"))
         (span (bs-org-agenda--active-span))
         (multi-day (not (memq span '(day 1)))))
    (cond
     ((org-entry-is-done-p)
      (org-entry-end-position))
     ((null gtd)
      nil)
     ((member gtd '("Calendar" "Habit"))
      nil)
     ((and multi-day
           (member gtd '("Delegated" "Tickler"))
           ts
           (string-match
            "<\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)"
            ts)
           (> (org-time-string-to-absolute (match-string 1 ts))
              (org-today)))
      nil)
     (has-deadline
      nil)
     (t
      (org-entry-end-position)))))

(defun bs-org-agenda--skip-unless-gtd-timestamp (relation)
  "Skip entry unless it is an open GTD item matching RELATION."
  (let ((gtd (org-entry-get (point) "ORG_GTD"))
        (ts (org-entry-get (point) "ORG_GTD_TIMESTAMP")))
    (if (and (not (org-entry-is-done-p))
             (member gtd '("Calendar" "Delegated" "Tickler"))
             ts
             (string-match
              "<\\([0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}\\)"
              ts)
             (let ((diff
                    (- (org-time-string-to-absolute
                        (match-string 1 ts))
                       (org-today))))
               (pcase relation
                 ('past (< diff 0))
                 ('today (and (= diff 0)
                              (not (equal gtd "Calendar")))))))
        nil
      (org-entry-end-position))))

;;;###autoload
(defun bs-org-agenda-skip-unless-past ()
  "Skip entry unless it is an overdue GTD timed or tickler item."
  (bs-org-agenda--skip-unless-gtd-timestamp 'past))

;;;###autoload
(defun bs-org-agenda-skip-unless-today ()
  "Skip entry unless it is a Delegated or Tickler item due today."
  (bs-org-agenda--skip-unless-gtd-timestamp 'today))

;;;###autoload
(defun bs-org-agenda-project-item-p (item)
  "Return non-nil when agenda ITEM belongs to an `org-gtd' project."
  (when-let* (((stringp item))
              ((> (length item) 0))
              (marker (get-text-property 0 'org-marker item))
              (buffer (marker-buffer marker))
              (project
               (with-current-buffer buffer
                 (when (derived-mode-p 'org-mode)
                   (org-entry-get marker "ORG_GTD_PROJECT")))))
    (unless (string-empty-p project)
      project)))

(provide 'bs-org-agenda)
;;; bs-org-agenda.el ends here
