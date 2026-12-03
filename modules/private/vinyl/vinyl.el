;;; vinyl.el --- Buffered YouTube audio playback -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'thingatpt)

(eval-and-compile
  (defconst vinyl--module-directory
    (file-name-directory (or load-file-name
                             (bound-and-true-p byte-compile-current-file)
                             buffer-file-name))
    "Directory containing Vinyl and its streaming helper.")
  (require 'vinyl-cache (expand-file-name "vinyl-cache.el" vinyl--module-directory)))

(defgroup vinyl nil
  "Stream YouTube audio using yt-dlp and mpv."
  :group 'multimedia)

(defcustom vinyl-mpv-program "mpv"
  "Executable used to play audio."
  :type 'string)

(defcustom vinyl-ytdlp-program "yt-dlp"
  "Executable used to download audio."
  :type 'string)

(defcustom vinyl-ytdlp-arguments
  '("--compat-options" "no-certifi" "--http-chunk-size" "1M")
  "Additional yt-dlp arguments.
Use system CA certificates and chunked requests by default.  Certificate
verification remains enabled."
  :type '(repeat string))

(defcustom vinyl-python-program "python3"
  "Python executable used to relay a growing download into mpv."
  :type 'string)

(defcustom vinyl-mpv-arguments nil
  "Additional mpv arguments, independent of shell aliases and mpv config."
  :type '(repeat string))

(defcustom vinyl-wslg-keep-audio-open
  (and (string-match-p "/mnt/wslg/" (or (getenv "PULSE_SERVER") "")) t)
  "Keep PulseAudio running with silence while paused on WSLg.
Enabled by default when PULSE_SERVER points into /mnt/wslg/.  This avoids
mpv's usual output stop/start transition on pause and resume, which may
trigger WSLg audio hangs.  It selects PulseAudio and enables mpv's
--audio-stream-silence workaround; ordinary pause state still controls
whether the track advances.
This changes mpv's audio synchronization/underrun behavior and is not a
general-purpose default for other systems.  Set to nil to disable it.
Changes apply to the next player started by `vinyl/play'."
  :type 'boolean)

(defun vinyl--audio-arguments ()
  "Return WSLg audio workaround arguments, before any user overrides."
  (when vinyl-wslg-keep-audio-open
    '("--ao=pulse" "--audio-stream-silence=yes")))

(defcustom vinyl-cache-megabytes 256
  "Maximum MiB of audio cached in each direction for seeking.
Seeking is limited to audio still in mpv's cache, not the entire video."
  :type 'natnum)

(defcustom vinyl-mode-line-title-width 40
  "Maximum display width of the current title in the mode line."
  :type 'natnum)

(defvar vinyl--title nil)
(defvar vinyl--artist nil)
(defvar vinyl--position nil "Current playback position in seconds, reported by mpv.")
(defvar vinyl--duration nil "Current track duration in seconds, reported by mpv.")
(defvar vinyl--url nil)
(defvar vinyl--paused nil)
(defvar vinyl--loading nil)
(defvar vinyl--directory nil)
(defvar vinyl--mode-line-string "")
;; This is a trusted, generated string; preserve its tooltip in the mode line.
;; Referencing the symbol also displays percent signs in titles literally.
(put 'vinyl--mode-line-string 'risky-local-variable t)

(defun vinyl--update-mode-line ()
  "Refresh the cached now-playing display without doing I/O at redisplay."
  (setq vinyl--mode-line-string
        (if (not vinyl--url)
            ""
          (let* ((title (or vinyl--title vinyl--url))
                 (short (truncate-string-to-width
                         (replace-regexp-in-string "[[:space:]]+" " " title)
                         vinyl-mode-line-title-width nil nil "…"))
                 (state (cond (vinyl--loading "Loading")
                              (vinyl--paused "Paused")
                              (t "Playing"))))
            (propertize (format "  %s: %s " state short)
                        'help-echo (format "%s: %s\n%s" state title vinyl--url)))))
  (force-mode-line-update t))

(defvar vinyl--entry nil)
(defvar vinyl--relay nil)
(defvar vinyl--remove-current nil)

(defun vinyl--refresh-title ()
  "Read cached title and artist metadata without another network request."
  (when vinyl--entry
    (let* ((metadata (vinyl-cache--metadata vinyl--entry))
           (source (vinyl-cache--source vinyl--entry))
           (title (or (alist-get 'title metadata) (alist-get 'title source))))
      (when (and (stringp title) (not (string-empty-p title)))
        (setq vinyl--title (substring-no-properties title)))
      (setq vinyl--artist
            (cl-find-if (lambda (value)
                          (and (stringp value) (not (string-blank-p value))))
                        (list (alist-get 'artist metadata) (alist-get 'artist source)
                              (alist-get 'channel metadata) (alist-get 'channel source)
                              (alist-get 'uploader metadata) (alist-get 'uploader source)))))))

(defvar vinyl--player nil)
(defvar vinyl--downloader nil)
(defvar vinyl--ipc nil)
(defvar vinyl--connect-timer nil)
(defvar vinyl--request-id 0)
(defconst vinyl--log-buffer "*vinyl*")

(defun vinyl--cleanup ()
  "Stop all playback processes and remove session temporary files."
  (when (timerp vinyl--connect-timer)
    (cancel-timer vinyl--connect-timer))
  (setq vinyl--connect-timer nil)
  ;; A successful downloader may have exited before its sentinel ran.
  (when (and vinyl--entry vinyl--downloader
             (eq (process-status vinyl--downloader) 'exit)
             (zerop (process-exit-status vinyl--downloader)))
    (ignore-errors (vinyl-cache--finish vinyl--entry)))
  ;; Clear ownership before deleting processes: their sentinels may run here.
  (let ((processes (list vinyl--ipc vinyl--downloader vinyl--relay vinyl--player))
        (directory vinyl--directory)
        (entry vinyl--entry)
        (remove vinyl--remove-current))
    (setq vinyl--ipc nil
          vinyl--player nil
          vinyl--downloader nil
          vinyl--relay nil
          vinyl--entry nil
          vinyl--remove-current nil
          vinyl--directory nil
          vinyl--title nil
          vinyl--artist nil
          vinyl--position nil
          vinyl--duration nil
          vinyl--url nil
          vinyl--paused nil
          vinyl--loading nil)
    (vinyl--update-mode-line)
    (dolist (process processes)
      (when (process-live-p process)
        (delete-process process)))
    (when (and directory (file-directory-p directory))
      (delete-directory directory t))
    (when entry
      (vinyl-cache--unlock entry)
      (condition-case err
          (progn
            (when (and remove (file-directory-p entry))
              (vinyl-cache--remove-inactive entry))
            (vinyl-cache--prune))
        (file-error (message "Vinyl: cache cleanup: %s" (error-message-string err)))))))

(defun vinyl--player-sentinel (process event)
  "Clean up when the current player PROCESS exits with EVENT."
  (when (and (eq process vinyl--player)
             (memq (process-status process) '(exit signal failed)))
    (let ((failed (not (zerop (process-exit-status process)))))
      (vinyl--cleanup)
      (if failed
          (message "Vinyl: player %s; see %s" (string-trim event) vinyl--log-buffer)
        (message "Vinyl: playback finished")))))

(defun vinyl--downloader-sentinel (process event)
  "Commit a successful download PROCESS or report its failure with EVENT."
  (when (and (eq process vinyl--downloader)
             (memq (process-status process) '(exit signal failed)))
    (condition-case err
        (if (and (eq (process-status process) 'exit)
                 (zerop (process-exit-status process))
                 (vinyl-cache--finish vinyl--entry))
            (progn
              (vinyl-cache--write (expand-file-name "status" vinyl--directory) "complete")
              (vinyl--refresh-title)
              (vinyl--update-mode-line)
              (vinyl-cache--prune))
          (vinyl--cleanup)
          (message "Vinyl: download did not complete (%s); see %s"
                   (string-trim event) vinyl--log-buffer))
      (error
       (vinyl--cleanup)
       (message "Vinyl: cache error: %s" (error-message-string err))))))

(defun vinyl--relay-sentinel (process event)
  "Report an unexpected failure of the audio relay PROCESS with EVENT."
  (when (and (eq process vinyl--relay)
             (memq (process-status process) '(exit signal failed))
             (not (zerop (process-exit-status process))))
    (vinyl--cleanup)
    (message "Vinyl: stream %s; see %s" (string-trim event) vinyl--log-buffer)))

(defun vinyl--handle-event (process response)
  "Update the now-playing display from the current PROCESS's RESPONSE."
  (when (eq process vinyl--ipc)
    (let ((event (alist-get 'event response))
          (property (alist-get 'name response))
          (data (alist-get 'data response)))
      (cond
       ((equal event "file-loaded")
        (setq vinyl--loading nil)
        (vinyl--refresh-title)
        (vinyl--update-mode-line))
       ((and (equal event "property-change") (equal property "pause"))
        (setq vinyl--paused (eq data t))
        (vinyl--refresh-title)
        (vinyl--update-mode-line))
       ((and (equal event "property-change") (equal property "time-pos"))
        ;; mpv may temporarily report unavailable properties during pause or
        ;; rebuffering.  Keep the last known progress until a real update;
        ;; session cleanup, not a transient notification, resets these values.
        (when (and (numberp data) (>= data 0))
          (setq vinyl--position data)))
       ((and (equal event "property-change") (equal property "duration"))
        (when (and (numberp data) (> data 0))
          (setq vinyl--duration data)
          ;; Also handles connecting after file-loaded has already fired.
          (setq vinyl--loading nil))
        (vinyl--refresh-title)
        (vinyl--update-mode-line))))))

(defun vinyl--ipc-filter (process output)
  "Handle newline-delimited JSON OUTPUT from mpv PROCESS."
  (let* ((text (concat (process-get process 'vinyl-partial) output))
         (lines (split-string text "\n")))
    (process-put process 'vinyl-partial (car (last lines)))
    (dolist (line (butlast lines))
      (unless (string-empty-p line)
        (condition-case nil
            (let* ((response (json-parse-string line :object-type 'alist))
                   (id (alist-get 'request_id response))
                   (pending (process-get process 'vinyl-pending))
                   (label (and pending (gethash id pending)))
                   (error-text (alist-get 'error response)))
              (vinyl--handle-event process response)
              (when label
                (remhash id pending)
                (unless (equal error-text "success")
                  (message "Vinyl: %s failed: %s" label error-text))))
          (error (message "Vinyl: invalid response from mpv; see %s"
                          vinyl--log-buffer)))))))

(defun vinyl--observe-progress ()
  "Ensure the current IPC connection reports position and duration.
Also upgrades connections created before progress tracking was loaded.
Re-registering observers sends their current values immediately, even when
paused.  A process-local marker prevents duplicates on subsequent opens."
  (when (and vinyl--player (process-live-p vinyl--player)
             vinyl--ipc (process-live-p vinyl--ipc)
             (not (process-get vinyl--ipc 'vinyl-progress-observed)))
    ;; Old connections already observed duration without retaining it.  Remove
    ;; both IDs first so reopening after a reload doesn't duplicate observers.
    (vinyl--send '("unobserve_property" 2) "reset duration observer")
    (vinyl--send '("unobserve_property" 3) "reset position observer")
    (vinyl--send '("observe_property" 2 "duration") "observe duration")
    (vinyl--send '("observe_property" 3 "time-pos") "observe position")
    (process-put vinyl--ipc 'vinyl-progress-observed t)))

(defun vinyl--connect (player socket attempts)
  "Connect to PLAYER's SOCKET, retrying up to ATTEMPTS times."
  (when (eq player vinyl--player)
    (setq vinyl--connect-timer nil)
    (when (process-live-p player)
      (condition-case nil
          (let ((ipc (make-network-process
                      :name "vinyl-ipc" :family 'local :service socket
                      :coding 'utf-8-unix :noquery t
                      :filter #'vinyl--ipc-filter
                      :sentinel #'ignore)))
            (process-put ipc 'vinyl-pending (make-hash-table :test #'eql))
            (setq vinyl--ipc ipc)
            (vinyl--refresh-title)
            (vinyl--update-mode-line)
            (vinyl--send '("observe_property" 1 "pause") "observe pause")
            (vinyl--observe-progress))
        (file-error
         (if (> attempts 0)
             (setq vinyl--connect-timer
                   (run-at-time 0.1 nil #'vinyl--connect
                                player socket (1- attempts)))
           (vinyl--cleanup)
           (message "Vinyl: timed out connecting to mpv; see %s"
                    vinyl--log-buffer)))))))

(defun vinyl--require-track ()
  "Signal a user error unless a player is running."
  (unless (and vinyl--player (process-live-p vinyl--player))
    (user-error "Vinyl: no track is playing")))

(defun vinyl--send (command label)
  "Send mpv COMMAND, reporting failures using LABEL."
  (vinyl--require-track)
  (unless (and vinyl--ipc (process-live-p vinyl--ipc))
    (user-error "Vinyl: player is still starting; try again shortly"))
  (let ((id (cl-incf vinyl--request-id)))
    (puthash id label (process-get vinyl--ipc 'vinyl-pending))
    (condition-case err
        (process-send-string
         vinyl--ipc
         (concat (json-encode `((command . ,(vconcat command))
                                (request_id . ,id)))
                 "\n"))
      (error
       (remhash id (process-get vinyl--ipc 'vinyl-pending))
       (user-error "Vinyl: cannot contact mpv: %s" (error-message-string err))))))

(declare-function org-element-context "org-element" (&optional element))
(declare-function org-element-lineage "org-element" (datum &optional types with-self))
(declare-function org-element-property "org-element" (property element))
(declare-function markdown-link-url "markdown-mode" ())

(defun vinyl--url-at-point ()
  "Return the HTTP(S) URL at point, including named links."
  (let ((url
         (or (get-text-property (point) 'shr-url)
             (when (derived-mode-p 'org-mode)
               (require 'org-element)
               (let ((link (org-element-lineage
                            (org-element-context) '(link) t)))
                 (when link (org-element-property :raw-link link))))
             (when (and (derived-mode-p 'markdown-mode)
                        (fboundp 'markdown-link-url))
               (markdown-link-url))
             (thing-at-point 'url t))))
    (when (and (stringp url) (string-match-p "\\`https?://" url))
      (substring-no-properties url))))

(defun vinyl--read-url (force-prompt)
  "Use the link at point, or prompt when absent or FORCE-PROMPT is non-nil."
  (let ((url (vinyl--url-at-point)))
    (if (and url (not force-prompt))
        url
      (read-string "YouTube URL: " url))))

(defun vinyl--download-command (entry url)
  "Build a resumable native download command for ENTRY and URL."
  (let* ((source (vinyl-cache--source entry))
         (format-id (alist-get 'format_id source)))
    (append
     (list vinyl-ytdlp-program "--ignore-config") vinyl-ytdlp-arguments
     (list "--no-playlist" "--no-progress" "--no-simulate" "--continue" "--part"
           "--downloader" "native" "--fixup" "never"
           ;; Live streams otherwise grow without bound in the persistent cache.
           "--match-filters" "!is_live & live_status != is_upcoming"
           "-f" (if (and (file-exists-p (expand-file-name "audio.part" entry))
                         (stringp format-id) (not (string-empty-p format-id)))
                    format-id
                  "bestaudio[protocol=https]/bestaudio[protocol=http]")
           "--print-to-file"
           "before_dl:%(.{id,title,artist,channel,uploader,extractor_key,format_id,ext,is_live,live_status})j"
           (expand-file-name "source.json" entry)
           "-o" (expand-file-name "audio" entry) "--" url))))

;;;###autoload
(defun vinyl/play (url)
  "Play URL's cached audio or stream it immediately while saving to disk.
Replace any current track.  Interactively use the link at point, or prompt
if absent.  With a prefix argument, always prompt.  Cached tracks play
locally with full seeking; new downloads retain a seekable memory buffer."
  (interactive (list (vinyl--read-url current-prefix-arg)))
  (setq url (string-trim url))
  (unless (string-match-p "\\`https?://[^[:space:]]+\\'" url)
    (user-error "Vinyl: enter an HTTP(S) video URL"))
  (let* ((entry (vinyl-cache--entry url))
         (cached (vinyl-cache--complete-p entry))
         (default-directory temporary-file-directory))
    ;; Cache hits need neither a network connection nor the downloader/helper.
    (dolist (program (if cached (list vinyl-mpv-program)
                      (list vinyl-mpv-program vinyl-ytdlp-program
                            vinyl-python-program "mkfifo")))
      (unless (executable-find program)
        (user-error "Vinyl: cannot find executable %s" program)))
    (when (and (not (equal entry vinyl--entry)) (vinyl-cache--locked-p entry))
      (user-error "Vinyl: this cached track is already in use"))
    (vinyl--cleanup)
    (condition-case err
        (progn
          (vinyl-cache--lock entry)
          (setq vinyl--entry entry)
          (vinyl-cache--touch entry url)
          ;; Cleanup can evict an over-budget entry; recheck after acquiring it.
          (setq cached (vinyl-cache--complete-p entry))
          (vinyl-cache--prune)
          (setq vinyl--directory (make-temp-file "/tmp/vinyl-" t))
          (let* ((fifo (expand-file-name "audio" vinyl--directory))
                 (socket (expand-file-name "mpv.sock" vinyl--directory))
                 (status (expand-file-name "status" vinyl--directory))
                 (audio (expand-file-name "audio" entry))
                 (cache (format "%dMiB" vinyl-cache-megabytes))
                 (log (get-buffer-create vinyl--log-buffer)))
            (with-current-buffer log
              (let ((inhibit-read-only t))
                (goto-char (point-max))
                (insert (format "\nVinyl (%s): %s\n" (if cached "cached" "streaming") url))))
            (unless cached
              ;; An uncommitted final file is resumable, never a cache hit.
              (when (file-exists-p audio)
                (if (file-exists-p (concat audio ".part"))
                    (delete-file audio)
                  (rename-file audio (concat audio ".part"))))
              (unless (zerop (call-process "mkfifo" nil log nil fifo))
                (error "Could not create audio FIFO"))
              (vinyl-cache--write status "running"))
            (setq vinyl--player
                  (make-process
                   :name "vinyl-mpv" :buffer log :stderr log
                   :noquery t :connection-type 'pipe
                   :command
                   (append
                    (list vinyl-mpv-program "--no-config" "--no-terminal"
                          "--no-video" "--ytdl=no" "--cache=yes"
                          "--demuxer-seekable-cache=yes"
                          "--demuxer-readahead-secs=3600000"
                          (concat "--demuxer-max-bytes=" cache)
                          (concat "--demuxer-max-back-bytes=" cache)
                          (concat "--input-ipc-server=" socket))
                    (vinyl--audio-arguments)
                    vinyl-mpv-arguments (list "--" (if cached audio fifo)))
                   :sentinel #'vinyl--player-sentinel))
            (unless cached
              (let ((command (vinyl--download-command entry url))
                    (source (expand-file-name "source.json" entry)))
                ;; --print-to-file appends: discard old metadata after preserving
                ;; its format ID in COMMAND, so each download has one JSON object.
                (when (file-exists-p source) (delete-file source))
                (setq vinyl--downloader
                      (make-process
                       :name "vinyl-ytdlp" :buffer log :stderr log
                       :noquery t :connection-type 'pipe :command command
                       :sentinel #'vinyl--downloader-sentinel)))
              (setq vinyl--relay
                    (make-process
                     :name "vinyl-stream" :buffer log :stderr log
                     :noquery t :connection-type 'pipe
                     :command (list vinyl-python-program
                                    (expand-file-name "stream.py" vinyl--module-directory)
                                    entry fifo status)
                     :sentinel #'vinyl--relay-sentinel)))
            (setq vinyl--url url vinyl--loading t)
            (vinyl--refresh-title)
            (vinyl--update-mode-line)
            (vinyl--connect vinyl--player socket 300)
            (message "Vinyl: loading %s%s" url (if cached " (cached)" ""))))
      (error
       (vinyl--cleanup)
       (signal (car err) (cdr err))))))

(defun vinyl--parse-duration (duration)
  "Convert signed DURATION text to seconds.
Accept hours, minutes, and seconds (h/m/s, case insensitive), e.g. 1h 35m,
-32m 30s, or 1h35m.  A bare number means seconds; decimals are supported.
One optional leading sign applies to the whole duration.  Duplicate units,
internal signs, colon notation, and unrecognized text are rejected."
  (unless (stringp duration)
    (user-error "Vinyl: enter a duration such as 1h 35m or -32m 30s"))
  (let* ((text (downcase (string-trim duration)))
         (sign (if (string-prefix-p "-" text) -1 1))
         (number "\\(?:[0-9]+\\(?:\\.[0-9]+\\)?\\|\\.[0-9]+\\)")
         (token (concat "\\`[[:space:]]*\\(" number "\\)[[:space:]]*\\([hms]\\)"))
         (seconds 0)
         (position 0)
         units)
    (when (or (string-prefix-p "-" text) (string-prefix-p "+" text))
      (setq text (string-trim (substring text 1))))
    (when (string-empty-p text)
      (user-error "Vinyl: enter a duration such as 1h 35m or -32m 30s"))
    (when (string-match-p "[+-]" text)
      (user-error "Vinyl: use one leading sign for the whole duration"))
    (if (string-match-p (concat "\\`" number "\\'") text)
        (setq seconds (string-to-number text))
      (while (< position (length text))
        (let ((remaining (substring text position)))
          (unless (string-match token remaining)
            (user-error "Vinyl: invalid duration; use h, m, s (not colon notation)"))
          (let ((value (string-to-number (match-string 1 remaining)))
                (unit (match-string 2 remaining))
                (end (match-end 0)))
            (when (member unit units)
              (user-error "Vinyl: duplicate duration unit %s" unit))
            (push unit units)
            (cl-incf seconds (* value (pcase unit ("h" 3600) ("m" 60) (_ 1))))
            (cl-incf position end)))))
    (* sign seconds)))

;;;###autoload
(defun vinyl/skip (duration)
  "Seek by signed DURATION text, e.g. 1h 35m or -32m 30s.
A leading minus seeks backwards by the entire duration.  Bare numbers mean
seconds.  While streaming, seeks are limited to mpv's memory buffer;
completed cache entries play as normal local files with full seeking."
  (interactive
   (progn
     (vinyl--require-track)
     (list (read-string "Skip (+forward, -back; e.g. 1h 35m or -32m 30s): "))))
  (vinyl--require-track)
  (vinyl--send (list "seek" (vinyl--parse-duration duration) "relative+exact") "skip"))

(defvar vinyl--recent-history nil
  "Minibuffer history for the recent-track picker.")

(defun vinyl--recent-annotation (track)
  "Return a completion annotation with TRACK's cache status and play time."
  (let* ((played (plist-get track :last-played))
         (age (max 0 (- (float-time) played)))
         (when-played
          (cond ((zerop played) "unknown last play")
                ((< age 60) "just now")
                ((< age 3600) (format "%dm ago" (floor age 60)))
                ((< age 86400) (format "%dh ago" (floor age 3600)))
                ((< age 172800) "yesterday")
                ((< age 604800) (format "%dd ago" (floor age 86400)))
                (t (format-time-string "%Y-%m-%d" (seconds-to-time played))))))
    (propertize (format "  %-7s  %s"
                        (if (plist-get track :complete) "cached" "partial")
                        when-played)
                'face 'completions-annotations)))

;;;###autoload
(defun vinyl/recent ()
  "Pick a cached track with Emacs completion and play it.
Use the configured completion styles and frontend, preserving newest-first
order.  Completed tracks play locally; partial tracks resume downloading.
Cancelling or selecting an entry that disappeared leaves playback alone."
  (interactive)
  (let* ((tracks (vinyl-cache--recent))
         (candidates
          (mapcar (lambda (track)
                    (cons (format "%s [%s]" (plist-get track :title)
                                  (plist-get track :key))
                          track))
                  tracks)))
    (unless candidates
      (user-error "Vinyl: no playable tracks in the cache"))
    (let* ((table
            (lambda (string predicate action)
              (if (eq action 'metadata)
                  `(metadata
                    (category . vinyl-track)
                    (display-sort-function . identity)
                    (cycle-sort-function . identity)
                    (annotation-function
                     . ,(lambda (candidate)
                          (when-let* ((track (cdr (assoc candidate candidates))))
                            (vinyl--recent-annotation track)))))
                (complete-with-action action candidates string predicate))))
           (choice (completing-read "Vinyl recent track: " table nil t
                                    nil 'vinyl--recent-history))
           (selected (cdr (assoc choice candidates)))
           ;; Revalidate after the minibuffer closes: another Emacs may have
           ;; evicted the entry.  Do not interrupt playback or redownload it.
           (track (and selected (vinyl-cache--track (plist-get selected :entry)))))
      (unless track
        (user-error "Vinyl: selected track is no longer available in the cache"))
      (vinyl/play (plist-get track :url)))))

;;;###autoload
(defun vinyl/stop ()
  "Close the player and stop downloading, preserving reusable cached audio."
  (interactive)
  (vinyl--cleanup)
  (message "Vinyl: stopped"))

;;;###autoload
(defun vinyl/toggle-pause ()
  "Toggle the current track between playing and paused."
  (interactive)
  ;; Let mpv toggle its actual state atomically, not a possibly stale UI value.
  (vinyl--send '("cycle" "pause") "toggle pause"))

;;;###autoload
(defun vinyl/pause ()
  "Pause the current audio track."
  (interactive)
  (vinyl--send '("set_property" "pause" t) "pause"))

;;;###autoload
(defun vinyl/resume ()
  "Resume the current audio track."
  (interactive)
  (vinyl--send '("set_property" "pause" :json-false) "resume"))

;;;###autoload
(defun vinyl/cache-clear ()
  "Clear inactive cached tracks after confirmation, keeping the active track."
  (interactive)
  (when (yes-or-no-p "Delete all inactive Vinyl cached audio (including partial downloads)? ")
    (message "Vinyl: removed %d cached tracks; active tracks were kept"
             (vinyl-cache--prune t))))

;;;###autoload
(defun vinyl/cache-remove-current ()
  "Remove the current track's cached audio when playback stops."
  (interactive)
  (vinyl--require-track)
  (setq vinyl--remove-current t)
  (message "Vinyl: current track will be removed from the cache when playback stops"))

(defun vinyl--register-mode-line ()
  "Register the cached display in `global-mode-string', safely on reload."
  (unless (listp global-mode-string)
    (setq global-mode-string (list global-mode-string)))
  ;; Migrate the old bare-symbol entry.  When it was first in the list,
  ;; Emacs interpreted the whole list as a conditional, hiding Vinyl.
  (setq global-mode-string (remq 'vinyl--mode-line-string global-mode-string))
  ;; A nested concatenation is safe even when global-mode-string was nil.
  ;; Referencing the cached symbol keeps redisplay free of I/O and :eval.
  (add-to-list 'global-mode-string '("" vinyl--mode-line-string) t))

;; Doom modeline's right-hand misc-info segment renders global-mode-string.
(vinyl--register-mode-line)
(add-hook 'kill-emacs-hook #'vinyl--cleanup)

(autoload 'vinyl/menu (expand-file-name "vinyl-menu.el" vinyl--module-directory)
  "Open the Vinyl playback menu." t)

(provide 'vinyl)
;;; vinyl.el ends here
