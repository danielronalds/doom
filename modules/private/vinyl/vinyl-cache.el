;;; vinyl-cache.el --- Persistent audio cache for Vinyl -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'url-parse)
(require 'url-util)

(defgroup vinyl-cache nil
  "Persistent, resumable downloads for Vinyl."
  :group 'multimedia)

(defcustom vinyl-cache-directory
  (expand-file-name "vinyl/" (or (getenv "XDG_CACHE_HOME") "~/.cache/"))
  "Directory containing cached audio and metadata."
  :type 'directory)

(defcustom vinyl-cache-max-bytes (* 5 1024 1024 1024)
  "Maximum size of inactive and active cached files, in bytes.
Least recently played inactive entries are evicted first.  Active entries
are never evicted, so the limit can temporarily be exceeded during playback."
  :type 'natnum)

(defun vinyl-cache--key (url)
  "Return a safe cache key for URL, normalizing YouTube video variants."
  (let* ((parsed (url-generic-parse-url url))
         (host (downcase (or (url-host parsed) "")))
         (path (car (split-string (url-filename parsed) "?")))
         (query (cadr (split-string (url-filename parsed) "?")))
         (id
          (cond
           ((member host '("youtu.be" "www.youtu.be"))
            (cadr (split-string path "/")))
           ((member host '("youtube.com" "www.youtube.com" "m.youtube.com"
                           "music.youtube.com" "youtube-nocookie.com"
                           "www.youtube-nocookie.com"))
            (if (string-match "\\`/\\(?:shorts\\|embed\\|live\\)/\\([^/]+\\)" path)
                (match-string 1 path)
              (cadr (assoc "v" (url-parse-query-string (or query "")))))))))
    (if (and id (string-match-p "\\`[[:alnum:]_-]\\{11\\}\\'" id))
        (concat "youtube/" id)
      ;; Other yt-dlp-supported HTTP URLs remain usable, without cross-URL dedup.
      (concat "other/" (secure-hash 'sha256 url)))))

(defun vinyl-cache--entry (url)
  "Return URL's entry directory without creating it."
  (expand-file-name (vinyl-cache--key url) vinyl-cache-directory))

(defun vinyl-cache--read (file)
  "Read JSON object FILE, returning nil for absent or invalid metadata."
  (when (file-readable-p file)
    (condition-case nil
        (with-temp-buffer
          (insert-file-contents file)
          (let ((object (json-parse-buffer :object-type 'alist
                                           :null-object nil :false-object :json-false)))
            (and (listp object) object)))
      (error nil))))

(defun vinyl-cache--write (file object)
  "Atomically write OBJECT as JSON to FILE."
  (let ((temporary (make-temp-file (expand-file-name ".metadata-" (file-name-directory file)))))
    (unwind-protect
        (progn
          (let ((coding-system-for-write 'utf-8-unix))
            (with-temp-file temporary (insert (json-encode object) "\n")))
          (rename-file temporary file t))
      (when (file-exists-p temporary) (delete-file temporary)))))

(defun vinyl-cache--metadata (entry)
  "Return persistent metadata for ENTRY."
  (vinyl-cache--read (expand-file-name "metadata.json" entry)))

(defun vinyl-cache--source (entry)
  "Return yt-dlp's pre-download metadata for ENTRY."
  (vinyl-cache--read (expand-file-name "source.json" entry)))

(defun vinyl-cache--size (directory)
  "Return the total size of regular files in DIRECTORY, without following links."
  (let ((total 0))
    (dolist (file (directory-files directory t directory-files-no-dot-files-regexp))
      (unless (file-symlink-p file)
        (cl-incf total
                 (if (file-directory-p file)
                     (vinyl-cache--size file)
                   (or (file-attribute-size (file-attributes file)) 0)))))
    total))

(defun vinyl-cache--complete-p (entry)
  "Return non-nil only for a committed, nonempty, size-checked audio ENTRY."
  (let* ((metadata (vinyl-cache--metadata entry))
         (audio (expand-file-name "audio" entry))
         (attributes (and (file-regular-p audio) (not (file-symlink-p audio))
                          (file-attributes audio)))
         (size (and attributes (file-attribute-size attributes))))
    (and (eq (alist-get 'complete metadata) t)
         size (> size 0) (equal size (alist-get 'size metadata)))))

(defun vinyl-cache--touch (entry url)
  "Record a play of URL in ENTRY, preserving completion and title metadata."
  (let ((metadata (vinyl-cache--metadata entry)))
    (setf (alist-get 'url metadata) url
          (alist-get 'last_played metadata) (float-time))
    (vinyl-cache--write (expand-file-name "metadata.json" entry) metadata)))

(defun vinyl-cache--finish (entry)
  "Commit successfully downloaded ENTRY.  Return nil if audio is incomplete.
Only the downloader's successful-exit sentinel should call this function."
  (let* ((source (vinyl-cache--source entry))
         (audio (expand-file-name "audio" entry))
         (attributes (and (file-regular-p audio) (file-attributes audio)))
         (size (and attributes (file-attribute-size attributes))))
    (when (and source size (> size 0)
               (not (file-exists-p (concat audio ".part")))
               (not (eq (alist-get 'is_live source) t))
               (not (member (alist-get 'live_status source) '("is_live" "is_upcoming"))))
      (let ((metadata (vinyl-cache--metadata entry)))
        (dolist (key '(id title artist channel uploader format_id ext extractor_key))
          (setf (alist-get key metadata) (alist-get key source)))
        (setf (alist-get 'complete metadata) t
              (alist-get 'size metadata) size)
        (vinyl-cache--write (expand-file-name "metadata.json" entry) metadata))
      t)))

(defun vinyl-cache--locked-p (entry)
  "Return non-nil if ENTRY is locked by this or another Emacs."
  (file-locked-p (expand-file-name "audio" entry)))

(defun vinyl-cache--lock (entry)
  "Acquire ENTRY's download/playback lock, or signal a user error."
  (when (vinyl-cache--locked-p entry)
    (user-error "Vinyl: this cached track is already in use"))
  (make-directory entry t)
  (set-file-modes entry #o700)
  (let ((create-lockfiles t))
    (lock-file (expand-file-name "audio" entry))))

(defun vinyl-cache--unlock (entry)
  "Release this Emacs's lock on ENTRY."
  (when (eq (vinyl-cache--locked-p entry) t)
    (unlock-file (expand-file-name "audio" entry))))

(defun vinyl-cache--remove-inactive (entry)
  "Remove ENTRY only after acquiring its lock without asking to steal one."
  (unless (vinyl-cache--locked-p entry)
    (condition-case nil
        (cl-letf (((symbol-function 'ask-user-about-lock)
                   (lambda (file opponent)
                     (signal 'file-locked (list file opponent)))))
          ;; Lock acquisition is atomic with respect to another Emacs starting
          ;; playback between our initial lock check and the deletion.
          (vinyl-cache--lock entry)
          (unwind-protect
              (progn (delete-directory entry t) t)
            (vinyl-cache--unlock entry)))
      (file-locked nil)
      (user-error nil))))

(defun vinyl-cache--entries ()
  "List cache entry directories, ignoring symlinks and unrelated files."
  (let (entries)
    (dolist (namespace '("youtube" "other"))
      (let ((directory (expand-file-name namespace vinyl-cache-directory)))
        (when (and (file-directory-p directory) (not (file-symlink-p directory)))
          (dolist (entry (directory-files directory t directory-files-no-dot-files-regexp))
            (when (and (file-directory-p entry) (not (file-symlink-p entry)))
              (push entry entries))))))
    entries))

(defun vinyl-cache--track (entry)
  "Describe playable cached ENTRY, or return nil for unusable metadata/audio.
Read local files only.  Completed entries must pass the size check; partial
entries need resumable audio and a known format from source metadata."
  (condition-case nil
      (let* ((metadata (vinyl-cache--metadata entry))
             (source (vinyl-cache--source entry))
             (url (alist-get 'url metadata))
             (complete (vinyl-cache--complete-p entry))
             (format-id (alist-get 'format_id source))
             (partial
              (and (not (eq (alist-get 'complete metadata) t))
                   (stringp format-id) (not (string-empty-p format-id))
                   (cl-some
                    (lambda (name)
                      (let* ((file (expand-file-name name entry))
                             (attributes (and (not (file-symlink-p file))
                                              (file-regular-p file)
                                              (file-attributes file))))
                        (and attributes (> (file-attribute-size attributes) 0))))
                    '("audio.part" "audio"))))
             (key (file-relative-name entry (file-name-as-directory
                                             (expand-file-name vinyl-cache-directory))))
             (title (cl-find-if (lambda (value)
                                 (and (stringp value) (not (string-blank-p value))))
                               (list (alist-get 'title metadata)
                                     (alist-get 'title source))))
             (played (alist-get 'last_played metadata)))
        (when (and (or complete partial)
                   (stringp url) (string-match-p "\\`https?://[^[:space:]]+\\'" url)
                   ;; Don't let corrupt metadata select a different track.
                   (equal (directory-file-name entry)
                          (directory-file-name (vinyl-cache--entry url)))
                   (not (eq (alist-get 'is_live source) t))
                   (not (member (alist-get 'live_status source) '("is_live" "is_upcoming"))))
          (list :entry entry :url url :key key
                :title (if title
                           (string-trim (replace-regexp-in-string "[[:space:][:cntrl:]]+" " " title))
                         (file-name-nondirectory (directory-file-name entry)))
                :complete complete
                :last-played (if (and (numberp played) (> played 0)) played 0))))
    ;; Entries may disappear during eviction in another Emacs.  Bad metadata
    ;; should hide that entry, not prevent browsing the rest of the cache.
    (error nil)))

(defun vinyl-cache--recent ()
  "Return usable cached tracks, ordered by most recently played first."
  (let ((entries (condition-case nil (vinyl-cache--entries) (file-error nil))))
    (sort (delq nil (mapcar #'vinyl-cache--track entries))
          (lambda (a b)
            (let ((a-time (plist-get a :last-played))
                  (b-time (plist-get b :last-played)))
              (if (= a-time b-time)
                  (string-lessp (plist-get a :key) (plist-get b :key))
                (> a-time b-time)))))))

(defun vinyl-cache--prune (&optional clear)
  "Evict inactive entries to meet the size limit, or all inactive if CLEAR.
Return the number of removed entries.  Include partial downloads in the limit."
  (let* ((entries (mapcar
                   (lambda (entry)
                     (let ((last-played (alist-get 'last_played (vinyl-cache--metadata entry))))
                       (list entry (vinyl-cache--size entry)
                             (if (numberp last-played) last-played 0))))
                   (vinyl-cache--entries)))
         (total (cl-loop for entry in entries sum (nth 1 entry)))
         (removed 0))
    (dolist (item (sort entries (lambda (a b) (< (nth 2 a) (nth 2 b)))))
      (when (and (or clear (> total vinyl-cache-max-bytes))
                 (vinyl-cache--remove-inactive (car item)))
        (cl-decf total (nth 1 item))
        (cl-incf removed)))
    removed))

(provide 'vinyl-cache)
;;; vinyl-cache.el ends here
