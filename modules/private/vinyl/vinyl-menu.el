;;; vinyl-menu.el --- Playback popup for Vinyl -*- lexical-binding: t; -*-

(require 'vinyl)
(require 'face-remap)

(defcustom vinyl-menu-frame-rate 10
  "Target frames per second for the Vinyl menu animation.
Must be a positive integer.  Close and reopen the menu after changing it.
Animation speeds and tonearm delays are independent of this setting."
  :type 'natnum
  :group 'vinyl)

(defface vinyl-menu-heading
  '((t (:inherit font-lock-keyword-face :weight bold)))
  "Section heading in the playback popup."
  :group 'vinyl)

(defface vinyl-menu-title
  '((t (:foreground "#ffffff" :weight bold)))
  "Current track title in white."
  :group 'vinyl)

(defface vinyl-menu-muted
  '((t (:inherit shadow)))
  "Secondary information and unfilled progress."
  :group 'vinyl)

(defface vinyl-menu-key
  '((t (:inherit font-lock-builtin-face :weight bold)))
  "Playback shortcut keys."
  :group 'vinyl)

(defface vinyl-menu-playing
  '((t (:inherit vinyl-menu-record-label :weight bold)))
  "Playing indicator."
  :group 'vinyl)

(defface vinyl-menu-waiting
  '((t (:inherit warning :weight bold)))
  "Paused or loading indicator."
  :group 'vinyl)

(defface vinyl-menu-progress
  '((t (:foreground "#ffffff")))
  "Plain white progress track."
  :group 'vinyl)

(defface vinyl-menu-record
  '((t (:inherit shadow)))
  "Muted record grooves and outer rim."
  :group 'vinyl)

(defface vinyl-menu-record-highlight
  '((t (:inherit default)))
  "Neutral reflections on the record and metal tonearm."
  :group 'vinyl)

(defface vinyl-menu-record-label
  '((t (:inherit font-lock-constant-face)))
  "Single accent color on the record's center label."
  :group 'vinyl)

(defconst vinyl-menu--buffer-name "*vinyl-menu*")
(defvar-local vinyl-menu--timer nil)
(defvar-local vinyl-menu--angle 0.6)
(defvar-local vinyl-menu--arm 0.0
  "Tonearm deployment: zero is parked, one is lowered onto the record.")
(defvar-local vinyl-menu--last-time nil)
(defvar-local vinyl-menu--paused-at nil
  "Time a pause was first observed, for the tonearm's one-second hold.")
(defvar-local vinyl-menu--spin-until nil
  "Deadline for the platter's one-second run-on after the arm parks.")
(defvar-local vinyl-menu--scroll-key nil)
(defvar-local vinyl-menu--scroll-start nil)

(defun vinyl-menu--record (theta &optional arm)
  "Return ASCII record rows rotated by THETA, with tonearm position ARM.
ARM ranges from zero (parked) to one (lowered onto the record).
Inspired by the terminal animation in comma-scripts/test.py.  Horizontal
coordinates compensate for terminal characters being taller than wide."
  (let ((radius 7) (width 33) (height 17) (shades " .:-=+*#%@") rows)
    (dotimes (y height)
      (let ((line (make-string width ?\s)))
        (dotimes (x width)
          (let* ((dx (/ (- x (/ width 2.0)) 2.0))
                 (dy (- y (/ height 2.0)))
                 (r (sqrt (+ (* dx dx) (* dy dy))))
                 (angle (atan dy dx))
                 (relative (- angle theta)))
            (aset line x
                  (cond
                   ((> r radius) ?\s)
                   ((> r (- radius 0.8)) ?O)
                   ((< r 0.7) ?o)
                   ((< r (* radius 0.33))
                    (cond ((and (> (cos relative) 0.93) (> r 1.5)) ?#)
                          ((and (> (cos (- relative float-pi)) 0.97)
                                (> r 1.5)) ?=)
                          ((> r (* radius 0.28)) ?:)
                          (t ?')))
                   (t
                    (let* ((ring (if (zerop (% (truncate (* r 2.2)) 2)) 1 0))
                           (sheen (expt (max 0.0 (cos (* 2 relative))) 6))
                           (index (+ (truncate (* sheen 6)) ring)))
                      (aref shades (min index (1- (length shades))))))))
            (when (<= r radius)
              (put-text-property
               x (1+ x) 'face
               (cond ((< r 0.7) 'vinyl-menu-record-highlight)
                     ((< r (* radius 0.33)) 'vinyl-menu-record-label)
                     ((and (<= r (- radius 0.8))
                           (memq (aref line x) '(?= ?+ ?* ?# ?% ?@)))
                      'vinyl-menu-record-highlight)
                     (t 'vinyl-menu-record))
               line))))
        (push line rows)))
    (vinyl-menu--draw-arm (nreverse rows) (or arm 0.0))))

(defun vinyl-menu--draw-arm (rows deployment)
  "Overlay a top-down tonearm on ROWS at DEPLOYMENT, between zero and one.
The pivot stays at the upper right.  The arm swings through a fixed-radius
arc, accounting for character aspect ratio.  Its cartridge shows a raised
stylus [^] until fully deployed, then a lowered stylus [v]."
  (let* ((deployment (max 0.0 (min 1.0 deployment)))
         (angle (+ (/ float-pi 2) (* 0.34 deployment)))
         (tip-x (round (+ 31 (* 22 (cos angle)))))
         (tip-y (round (+ 1 (* 11 (sin angle))))))
    (cl-labels ((stamp (x y text)
                  (when (and (>= y 0) (< y (length rows)))
                    (let ((row (nth y rows)))
                      (dotimes (index (length text))
                        (let ((column (+ x index)))
                          (when (and (>= column 0) (< column (length row)))
                            (aset row column (aref text index))
                            (put-text-property column (1+ column) 'face
                                               'vinyl-menu-record-highlight row))))))))
      (cl-loop for y from 2 to tip-y
               for x = (round (+ 31 (* (- tip-x 31) (/ (- y 1.0) (- tip-y 1)))))
               do (stamp x y (if (= tip-x 31) "|" "/")))
      (stamp (1- tip-x) tip-y (if (>= deployment 1.0) "[v]" "[^]"))
      (stamp 31 0 "=")
      (stamp 30 1 "(O)"))
    rows))

(defun vinyl-menu--text (text width &optional elapsed)
  "Fit sanitized TEXT into WIDTH display columns.
With ELAPSED seconds, scroll overflowing text at five columns per second,
holding at each end for 1.5 seconds.  The initial hold and non-scrolling
text are truncated with dots."
  (let* ((text (replace-regexp-in-string
                "[[:space:][:cntrl:]]+" " "
                (substring-no-properties (or text ""))))
         (overflow (- (string-width text) width)))
    (cond
     ((<= overflow 0) text)
     ((not (numberp elapsed))
      (let ((dots (make-string (min 3 width) ?.)))
        (concat (truncate-string-to-width text (- width (length dots))) dots)))
     (t
      (let* ((phase (mod (max 0 elapsed) (+ 3 (/ overflow 5.0))))
             (offset (min overflow (floor (* 5 (max 0 (- phase 1.5)))))))
        (if (< phase 1.5)
            (vinyl-menu--text text width)
          ;; Slice by display columns rather than characters (e.g. CJK titles).
          (truncate-string-to-width text (+ offset width) offset ?\s)))))))

(defun vinyl-menu--clip-pixels (text pixels)
  "Clip TEXT with dots to fit PIXELS using this buffer's actual fonts.
Column counts alone underestimate some fallback fonts, notably styled
Unicode letters and emoji.  Binary search avoids measuring every prefix."
  (if (<= (string-pixel-width text (current-buffer)) pixels)
      text
    (let ((dots "...") (low 0) (high (length text)))
      (when (> (string-pixel-width dots (current-buffer)) pixels)
        (setq dots ""))
      (while (< low high)
        (let ((mid (/ (+ low high 1) 2)))
          (if (<= (string-pixel-width (concat (substring text 0 mid) dots)
                                     (current-buffer))
                  pixels)
              (setq low mid)
            (setq high (1- mid)))))
      (concat (substring text 0 low) dots))))

(defun vinyl-menu--time (seconds)
  "Format SECONDS as m:ss or h:mm:ss, or a placeholder when unknown."
  (if (not (numberp seconds))
      "--:--"
    (let* ((total (floor (max 0 seconds)))
           (hours (/ total 3600))
           (minutes (% (/ total 60) 60))
           (secs (% total 60)))
      (if (> hours 0)
          (format "%d:%02d:%02d" hours minutes secs)
        (format "%02d:%02d" minutes secs)))))

(defun vinyl-menu--progress (position duration &optional width)
  "Draw POSITION within DURATION in WIDTH columns (default 29).
Unknown position or duration is shown as an unfilled bar."
  (let ((width (max 2 (or width 29))))
    (if (not (and (numberp position) (numberp duration) (> duration 0)))
        (make-string width ?━)
      (let ((index (floor (* (1- width) (max 0.0 (min 1.0 (/ (float position) duration)))))))
        (concat (make-string index ?━) "●" (make-string (- width index 1) ?━))))))

(defun vinyl-menu--style-row (text row status-face)
  "Style left-column TEXT on ROW, using STATUS-FACE for playback.
Apply faces after sanitizing so colors survive `vinyl-menu--text', but
before pixel clipping so measurements include bold text."
  (pcase row
    (0 (propertize text 'face 'vinyl-menu-heading))
    (2 (propertize text 'face 'vinyl-menu-title))
    ((or 3 7) (propertize text 'face 'vinyl-menu-muted))
    (5 (propertize text 'face status-face))
    (8
     (let ((marker (string-match "●" text)))
       (put-text-property 0 (length text) 'face 'vinyl-menu-progress text)
       (when marker
         (put-text-property marker (1+ marker) 'face 'vinyl-menu-record-label text))
       text))
    ((pred (lambda (index) (<= 10 index 15)))
     (when (string-match "  +" text)
       (put-text-property 0 (match-beginning 0) 'face 'vinyl-menu-key text))
     text)
    (_ text)))

(defun vinyl-menu--render ()
  "Render the controls beside the record using only cached playback state."
  (let* ((active (and vinyl--player (process-live-p vinyl--player)))
         (window (get-buffer-window (current-buffer) t))
         (body-width (if (windowp window) (window-body-width window) 70))
         (width (min 33 (max 1 (- body-width 37))))
         (title-width (max 1 (- width 4)))
         (pixel-column (and (display-graphic-p)
                            (string-pixel-width " " (current-buffer))))
         (key (list vinyl--url vinyl--title vinyl--artist width))
         (now (float-time))
         (_ (unless (equal key vinyl-menu--scroll-key)
              (setq vinyl-menu--scroll-key key vinyl-menu--scroll-start now)))
         (elapsed (- now vinyl-menu--scroll-start))
         (status (cond ((not active) "Stopped")
                       (vinyl--loading "Loading")
                       (vinyl--paused "Paused")
                       (t "Playing")))
         (status-face (cond ((not active) 'vinyl-menu-muted)
                            ((or vinyl--loading vinyl--paused) 'vinyl-menu-waiting)
                            (t 'vinyl-menu-playing)))
         (left (list "Now playing" ""
                     (vinyl-menu--text (if active (or vinyl--title vinyl--url)
                                        "No track playing") title-width elapsed)
                     (vinyl-menu--text (and active vinyl--artist) title-width elapsed)
                     "" status ""
                     (format "%s / %s"
                             (vinyl-menu--time vinyl--position)
                             (vinyl-menu--time vinyl--duration))
                     (vinyl-menu--progress vinyl--position vinyl--duration (min 29 width))
                     ""
                     (format "SPC       %s" (if vinyl--paused "Resume" "Pause"))
                     "← / →     Back / forward 10s"
                     "s         Skip by duration"
                     "r         Recent tracks"
                     "x         Stop"
                     "q         Close menu"))
         (inhibit-read-only t)
         (point (point)))
    (erase-buffer)
    (insert "\n")
    (cl-loop for right in (vinyl-menu--record vinyl-menu--angle vinyl-menu--arm)
             for row-index from 0
             do
      (let* ((text (vinyl-menu--text (pop left) width))
             ;; Title and artist get an extra margin before the record.
             (text-width (if (memq row-index '(2 3)) title-width width)))
        (setq text (vinyl-menu--style-row text row-index status-face))
        (when pixel-column
          (setq text (vinyl-menu--clip-pixels text (* text-width pixel-column))))
        (insert " " text
                (if pixel-column
                    ;; Anchor the record by pixels, not the title's char count.
                    (propertize " " 'display
                                `(space :align-to (,(round (* (+ width 4) pixel-column)))))
                  (make-string (- (+ width 3) (string-width text)) ?\s))
                right "\n")))
    (goto-char (min point (point-max)))
    (set-buffer-modified-p nil)))

(defun vinyl-menu--cancel-timer ()
  "Stop this menu buffer's redraw timer."
  (when (timerp vinyl-menu--timer)
    (cancel-timer vinyl-menu--timer))
  (setq vinyl-menu--timer nil vinyl-menu--last-time nil
        vinyl-menu--paused-at nil))

(defun vinyl-menu--tick (buffer)
  "Animate and refresh BUFFER while it is visible.
No network, file reads, or IPC requests are performed by this timer."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (get-buffer-window buffer t))
          (vinyl-menu--cancel-timer)
        (let* ((now (float-time))
               (elapsed (if vinyl-menu--last-time
                            (max 0 (- now vinyl-menu--last-time)) 0))
               (active (and vinyl--player (process-live-p vinyl--player)))
               (playing (and active (not vinyl--loading) (not vinyl--paused))))
          (if (and active vinyl--paused (not vinyl--loading))
              (unless vinyl-menu--paused-at
                (setq vinyl-menu--paused-at now))
            (setq vinyl-menu--paused-at nil))
          ;; Hold the arm for one second on pause.  Only count the part of
          ;; this frame after that deadline when moving it back to its rest.
          ;; Loading/stopping bypass the hold; resuming cancels it.
          (let ((previous-arm vinyl-menu--arm)
                (arm-elapsed (if vinyl-menu--paused-at
                                 (min elapsed (max 0 (- now vinyl-menu--paused-at 1)))
                               elapsed)))
            (setq vinyl-menu--arm
                  (if playing
                      (min 1.0 (+ vinyl-menu--arm (/ arm-elapsed 0.45)))
                    (max 0.0 (- vinyl-menu--arm (/ arm-elapsed 0.45)))))
            (when (and (> previous-arm 0) (zerop vinyl-menu--arm))
              (setq vinyl-menu--spin-until (+ now 1))))
          (when (or playing (and vinyl-menu--spin-until
                                 (>= now vinyl-menu--spin-until)))
            (setq vinyl-menu--spin-until nil))
          ;; Keep turning through the hold, return sweep, and one second
          ;; after parking.  This affects the animation, never audio playback.
          (when (or playing (> vinyl-menu--arm 0)
                    (and vinyl-menu--spin-until (< now vinyl-menu--spin-until)))
            (setq vinyl-menu--angle
                  (mod (+ vinyl-menu--angle (* 4.5 elapsed)) (* 2 float-pi))))
          (setq vinyl-menu--last-time now))
        (vinyl-menu--render)))))

(defun vinyl-menu--backward ()
  "Seek backward ten seconds."
  (interactive)
  (vinyl/skip "-10s"))

(defun vinyl-menu--forward ()
  "Seek forward ten seconds."
  (interactive)
  (vinyl/skip "10s"))

(defun vinyl-menu--quit ()
  "Close this menu without stopping playback."
  (interactive)
  (vinyl-menu--cancel-timer)
  (quit-window))

(defvar vinyl-menu-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "SPC") #'vinyl/toggle-pause)
    (define-key map (kbd "<left>") #'vinyl-menu--backward)
    (define-key map (kbd "<right>") #'vinyl-menu--forward)
    (define-key map (kbd "s") #'vinyl/skip)
    (define-key map (kbd "r") #'vinyl/recent)
    (define-key map (kbd "x") #'vinyl/stop)
    (define-key map (kbd "q") #'vinyl-menu--quit)
    map)
  "Quick controls in the Vinyl menu.")

(define-derived-mode vinyl-menu-mode special-mode "Vinyl"
  "A read-only playback menu with an animated record and quick controls."
  ;; Column counts are meaningful only with a monospaced default face.
  (buffer-face-set 'fixed-pitch)
  (setq-local truncate-lines t)
  (setq-local display-line-numbers nil)
  (setq-local cursor-type nil)
  (setq-local mode-line-format nil)
  (setq-local header-line-format nil)
  (setq-local buffer-undo-list t)
  (add-hook 'kill-buffer-hook #'vinyl-menu--cancel-timer nil t)
  (add-hook 'change-major-mode-hook #'vinyl-menu--cancel-timer nil t))

;;;###autoload
(defun vinyl/menu ()
  "Open the Vinyl popup, with controls on the left and a record on the right.
The record and tonearm follow playback.  Closing the menu leaves audio alone."
  (interactive)
  (unless (and (integerp vinyl-menu-frame-rate) (> vinyl-menu-frame-rate 0))
    (user-error "Vinyl: menu frame rate must be a positive integer"))
  ;; Reloading Vinyl doesn't recreate a running player's IPC connection.
  ;; Upgrade its subscriptions before displaying any cached progress.
  (vinyl--observe-progress)
  (let ((buffer (get-buffer-create vinyl-menu--buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'vinyl-menu-mode)
        (vinyl-menu-mode))
      ;; Also update an already-open menu after reloading the module.
      (unless (eq buffer-face-mode-face 'fixed-pitch)
        (buffer-face-set 'fixed-pitch)))
    (pop-to-buffer buffer
                   '((display-buffer-reuse-window display-buffer-in-side-window)
                     (side . bottom) (window-height . 20)))
    (with-current-buffer buffer
      (vinyl-menu--cancel-timer)
      (vinyl-menu--tick buffer)
      (let ((interval (/ 1.0 vinyl-menu-frame-rate)))
        (setq vinyl-menu--timer
              (run-at-time interval interval #'vinyl-menu--tick buffer))))))

(provide 'vinyl-menu)
;;; vinyl-menu.el ends here
