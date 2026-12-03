;;; tests.el --- Tests for Vinyl -*- lexical-binding: t; -*-

(require 'ert)
(require 'cl-lib)
(require 'vinyl)
(require 'vinyl-menu (expand-file-name "vinyl-menu.el" vinyl--module-directory))

(defmacro vinyl-test--isolated (&rest body)
  "Run BODY without affecting an existing Vinyl session."
  (declare (indent 0))
  `(let ((vinyl--player nil)
         (vinyl--downloader nil)
         (vinyl--relay nil)
         (vinyl--entry nil)
         (vinyl--remove-current nil)
         (vinyl-cache-directory (make-temp-file "/tmp/vinyl-test-cache-" t))
         (vinyl-cache-max-bytes (* 5 1024 1024 1024))
         (vinyl--ipc nil)
         (vinyl--directory nil)
         (vinyl--connect-timer nil)
         (vinyl--title nil)
         (vinyl--artist nil)
         (vinyl--position nil)
         (vinyl--duration nil)
         (vinyl--url nil)
         (vinyl--loading nil)
         (vinyl--paused nil)
         (vinyl--mode-line-string ""))
     (unwind-protect (progn ,@body)
       (vinyl--cleanup)
       (delete-directory vinyl-cache-directory t))))

(defun vinyl-test--wait (predicate &optional timeout)
  "Wait up to TIMEOUT seconds for PREDICATE."
  (let ((deadline (+ (float-time) (or timeout 8))))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (should (funcall predicate))))

(defun vinyl-test--settle ()
  "Wait until outstanding player commands have received replies."
  (vinyl-test--wait
   (lambda () (zerop (hash-table-count
                     (process-get vinyl--ipc 'vinyl-pending))))))

(defun vinyl-test--property (property)
  "Read mpv PROPERTY through an independent IPC connection."
  (let (ipc response)
    (unwind-protect
        (progn
          (setq ipc
                (make-network-process
                 :name "vinyl-test-ipc" :family 'local
                 :service (expand-file-name "mpv.sock" vinyl--directory)
                 :coding 'utf-8-unix :noquery t :sentinel #'ignore
                 :filter
                 (lambda (process text)
                   (let ((data (concat (process-get process 'partial) text)))
                     (while (string-match "\n" data)
                       (let ((line (substring data 0 (match-beginning 0))))
                         (setq data (substring data (match-end 0)))
                         (let ((object (json-parse-string line :object-type 'alist)))
                           (when (eq (alist-get 'request_id object) 999)
                             (setq response object)))))
                     (process-put process 'partial data)))))
          (process-send-string
           ipc (concat (json-encode
                        `((command . ["get_property" ,property])
                          (request_id . 999))) "\n"))
          (vinyl-test--wait (lambda () response))
          ;; mpv can accept IPC before the file has finished opening.
          (unless (equal (alist-get 'error response) "property unavailable")
            (should (equal (alist-get 'error response) "success")))
          (alist-get 'data response))
      (when (process-live-p ipc) (delete-process ipc)))))

(defun vinyl-test--fake-downloader (program fixture)
  "Write PROGRAM, a resumable fake yt-dlp copying FIXTURE slowly."
  (with-temp-file program
    (insert "#!/usr/bin/env python3\n"
            "import json, pathlib, sys, time\n"
            "args = sys.argv[1:]\n"
            "target = pathlib.Path(args[args.index('-o') + 1])\n"
            "part = pathlib.Path(str(target) + '.part')\n"
            "offset = part.stat().st_size if part.exists() else 0\n"
            "with (target.parent / 'attempts').open('a') as log:\n"
            "    log.write(str(offset) + '\\n')\n"
            "metadata = {'id': 'JA8rNFTpIdo', 'title': 'Test track 100%', 'format_id': '251', 'ext': 'webm', 'is_live': False}\n"
            "pathlib.Path(args[args.index('--print-to-file') + 2]).write_text(json.dumps(metadata))\n"
            "with open(" (json-encode fixture) ", 'rb') as src, part.open('ab') as out:\n"
            "    src.seek(offset)\n"
            "    while data := src.read(8192):\n"
            "        out.write(data)\n"
            "        out.flush()\n"
            "        time.sleep(0.02)\n"
            "part.replace(target)\n"))
  (set-file-modes program #o700))

(ert-deftest vinyl-url-at-point-plain-url-without-prompt ()
  (with-temp-buffer
    (insert "Play https://youtu.be/example?t=5 now")
    (goto-char 20)
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _) (ert-fail "Prompted over a URL"))))
      (let ((current-prefix-arg nil))
        (should (equal (eval (cadr (interactive-form #'vinyl/play)) t)
                       '("https://youtu.be/example?t=5")))))))

(ert-deftest vinyl-url-at-point-named-org-link ()
  (require 'org)
  (with-temp-buffer
    (org-mode)
    (insert "[[https://youtu.be/example][A favourite song]]")
    (search-backward "favourite")
    (should (equal (vinyl--read-url nil) "https://youtu.be/example"))))

(ert-deftest vinyl-url-at-point-rendered-link ()
  (with-temp-buffer
    (insert (propertize "A favourite song" 'shr-url "https://youtu.be/example"))
    (goto-char 5)
    (should (equal (vinyl--read-url nil) "https://youtu.be/example"))))

(ert-deftest vinyl-url-at-point-markdown-link ()
  (with-temp-buffer
    (setq major-mode 'markdown-mode)
    (insert "[A favourite song](https://youtu.be/example)")
    (goto-char 5)
    (cl-letf (((symbol-function 'markdown-link-url)
               (lambda () "https://youtu.be/example")))
      (should (equal (vinyl--read-url nil) "https://youtu.be/example")))))

(ert-deftest vinyl-url-prompt-fallback-and-prefix ()
  (with-temp-buffer
    (insert "No link here")
    (cl-letf (((symbol-function 'read-string)
               (lambda (_prompt initial)
                 (should-not initial)
                 "https://youtu.be/manual")))
      (should (equal (vinyl--read-url nil) "https://youtu.be/manual")))
    (erase-buffer)
    (insert "https://youtu.be/example")
    (goto-char 10)
    (cl-letf (((symbol-function 'read-string)
               (lambda (_prompt initial)
                 (should (equal initial "https://youtu.be/example"))
                 "https://youtu.be/override")))
      (should (equal (vinyl--read-url '(4)) "https://youtu.be/override")))))

(ert-deftest vinyl-mode-line-registration-safe-when-first-and-on-reload ()
  (dolist (initial '(nil (vinyl--mode-line-string)
                    (vinyl--mode-line-string (other-mode " other"))
                    " existing"))
    (let ((global-mode-string initial))
      (vinyl--register-mode-line)
      (let ((registered (copy-tree global-mode-string)))
        (vinyl--register-mode-line)
        (should (equal registered global-mode-string)))
      (should-not (memq 'vinyl--mode-line-string global-mode-string))
      (should (member '("" vinyl--mode-line-string) global-mode-string))
      ;; A leading symbol would make the outer list a conditional.
      (should-not (symbolp (car global-mode-string))))))

(ert-deftest vinyl-mode-line-title-state-and-cleanup ()
  (vinyl-test--isolated
    (vinyl--update-mode-line)
    (should (equal vinyl--mode-line-string ""))
    (setq vinyl--url "https://youtu.be/example"
          vinyl--loading t)
    (vinyl--update-mode-line)
    (should (string-match-p "Loading" vinyl--mode-line-string))
    (setq vinyl--title "My 100% favourite song"
          vinyl--loading nil)
    (vinyl--update-mode-line)
    (should (string-match-p "Playing: My 100% favourite song"
                            (substring-no-properties vinyl--mode-line-string)))
    (let ((vinyl-mode-line-title-width 12))
      (vinyl--update-mode-line)
      (should (string-match-p "…" vinyl--mode-line-string))
      (should (string-match-p "My 100% favourite song"
                              (get-text-property 0 'help-echo vinyl--mode-line-string))))
    (vinyl--cleanup)
    (should (equal vinyl--mode-line-string ""))))

(ert-deftest vinyl-mode-line-events-ignore-old-player ()
  (vinyl-test--isolated
    (let ((vinyl--ipc 'current))
      (setq vinyl--url "https://youtu.be/example"
            vinyl--loading t)
      (vinyl--handle-event 'old '((event . "file-loaded")))
      (should vinyl--loading)
      (vinyl--handle-event 'current '((event . "file-loaded")))
      (should-not vinyl--loading)
      (vinyl--handle-event 'current '((event . "property-change")
                                     (name . "pause") (data . t)))
      (should (string-match-p "Paused" vinyl--mode-line-string))
      (vinyl--handle-event 'current '((event . "property-change")
                                     (name . "pause") (data . :false)))
      (should (string-match-p "Playing" vinyl--mode-line-string)))))

(ert-deftest vinyl-title-metadata-is-json-not-audio ()
  (vinyl-test--isolated
    (setq vinyl--entry (expand-file-name "youtube/JA8rNFTpIdo" vinyl-cache-directory))
    (make-directory vinyl--entry t)
    (let ((file (expand-file-name "source.json" vinyl--entry)))
      (vinyl-cache--write file '((title . "A title with \"quotes\" and 100% music")))
      (vinyl--refresh-title)
      (should (equal vinyl--title "A title with \"quotes\" and 100% music"))
      (with-temp-file file (insert "incomplete"))
      (vinyl--refresh-title)
      (should (equal vinyl--title "A title with \"quotes\" and 100% music")))))

(ert-deftest vinyl-no-track-errors-before-skip-prompt ()
  (vinyl-test--isolated
    (cl-letf (((symbol-function 'read-string)
               (lambda (&rest _) (ert-fail "Prompted without a track"))))
      (should-error (call-interactively #'vinyl/skip) :type 'user-error))
    (should-error (vinyl/skip "5s") :type 'user-error)
    (should-error (vinyl/pause) :type 'user-error)
    (should-error (vinyl/resume) :type 'user-error)
    (should-error (vinyl/toggle-pause) :type 'user-error)))

(ert-deftest vinyl-stop-is-idempotent-and-clears-display ()
  (vinyl-test--isolated
    (setq vinyl--url "https://youtu.be/JA8rNFTpIdo"
          vinyl--title "Test track"
          vinyl--paused t)
    (vinyl--update-mode-line)
    (vinyl/stop)
    (should-not vinyl--url)
    (should-not vinyl--paused)
    (should (equal vinyl--mode-line-string ""))
    (vinyl/stop)))

(ert-deftest vinyl-wslg-workaround-is-optional ()
  (let ((vinyl-wslg-keep-audio-open nil))
    (should-not (vinyl--audio-arguments)))
  (let ((vinyl-wslg-keep-audio-open t))
    (should (equal (vinyl--audio-arguments)
                   '("--ao=pulse" "--audio-stream-silence=yes")))))

(ert-deftest vinyl-control-command-shapes ()
  (let (commands)
    (cl-letf (((symbol-function 'vinyl--require-track) #'ignore)
              ((symbol-function 'vinyl--send)
               (lambda (command _label) (push command commands))))
      (vinyl/skip "5s")
      (vinyl/skip "-10s")
      (vinyl/pause)
      (vinyl/resume)
      (vinyl/toggle-pause)
      (should-error (vinyl/skip 5) :type 'user-error))
    (should (equal (nreverse commands)
                   '(("seek" 5 "relative+exact")
                     ("seek" -10 "relative+exact")
                     ("set_property" "pause" t)
                     ("set_property" "pause" :json-false)
                     ("cycle" "pause"))))))

(ert-deftest vinyl-invalid-url-preserves-track ()
  (let ((cleaned nil))
    (cl-letf (((symbol-function 'vinyl--cleanup)
               (lambda () (setq cleaned t))))
      (should-error (vinyl/play "not a URL") :type 'user-error)
      (should-error (vinyl/play "https://example.com/ with spaces") :type 'user-error)
      (should-not cleaned))))

(ert-deftest vinyl-missing-dependency-preserves-track ()
  (let ((cleaned nil))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) nil))
              ((symbol-function 'vinyl--cleanup)
               (lambda () (setq cleaned t))))
      (should-error (vinyl/play "https://youtu.be/example") :type 'user-error)
      (should-not cleaned))))

(ert-deftest vinyl-ipc-handles-fragmented-responses ()
  (let* ((process (make-pipe-process :name "vinyl-test-filter" :noquery t))
         (pending (make-hash-table :test #'eql))
         messages)
    (unwind-protect
        (progn
          (process-put process 'vinyl-pending pending)
          (puthash 1 "skip" pending)
          (puthash 2 "pause" pending)
          (cl-letf (((symbol-function 'message)
                     (lambda (format &rest args)
                       (push (apply #'format format args) messages))))
            (vinyl--ipc-filter process "{\"request_id\":1,\"error\":\"suc")
            (should (= (hash-table-count pending) 2))
            (vinyl--ipc-filter
             process "cess\"}\n{\"event\":\"idle\"}\n{\"request_id\":2,\"error\":\"failure\"}\n")
            (should (zerop (hash-table-count pending)))
            (should (equal messages '("Vinyl: pause failed: failure")))))
      (delete-process process))))

(ert-deftest vinyl-integration-play-controls-replace-cleanup ()
  (skip-unless (and (executable-find "mpv") (executable-find "ffmpeg")
                    (executable-find "mkfifo") (executable-find "python3")))
  (vinyl-test--isolated
    (let* ((directory (make-temp-file "/tmp/vinyl-test-" t))
           (fixture (expand-file-name "fixture.webm" directory))
           (fake-ytdlp (expand-file-name "yt-dlp" directory))
           (vinyl-ytdlp-program fake-ytdlp)
           (vinyl-wslg-keep-audio-open t)
           (vinyl-mpv-arguments '("--ao=null")))
      (unwind-protect
          (progn
            (should (zerop (call-process
                            "ffmpeg" nil nil nil "-v" "error" "-f" "lavfi"
                            "-i" "sine=frequency=440:duration=120"
                            "-c:a" "libopus" fixture)))
            (vinyl-test--fake-downloader fake-ytdlp fixture)
            (vinyl/play "https://youtu.be/JA8rNFTpIdo?x=1&y=2")
            (vinyl-test--wait
             (lambda () (and vinyl--ipc (process-live-p vinyl--ipc))))
            (vinyl-test--wait
             (lambda ()
               (let ((position (ignore-errors (vinyl-test--property "time-pos"))))
                 (and (numberp position) (> position 0)))))
            (vinyl-test--wait
             (lambda () (and (numberp vinyl--position) (> vinyl--position 0)
                             (numberp vinyl--duration) (> vinyl--duration 119))))
            ;; The WSLg options precede the null AO test override; no real
            ;; PulseAudio output or live-server stress is involved in this test.
            (should (member "--audio-stream-silence=yes" (process-command vinyl--player)))
            (should (equal (vinyl-test--property "current-ao") "null"))
            ;; Playback must start before the disk download completes.
            (should (process-live-p vinyl--downloader))
            ;; Reproduce a player started before menu progress support was
            ;; loaded: duration was observed but not saved, position wasn't
            ;; observed at all.  Opening the menu must upgrade it in place.
            (vinyl--send '("unobserve_property" 3) "simulate old connection")
            (vinyl-test--settle)
            (process-put vinyl--ipc 'vinyl-progress-observed nil)
            (setq vinyl--position nil vinyl--duration nil)
            (let ((player vinyl--player)
                  (vinyl-menu--buffer-name "*vinyl-menu-upgrade-test*"))
              (unwind-protect
                  (save-window-excursion
                    (vinyl/menu)
                    (vinyl-test--wait
                     (lambda () (and (numberp vinyl--position)
                                     (numberp vinyl--duration))))
                    (should (eq player vinyl--player))
                    (vinyl-menu--render)
                    (should-not (string-match-p "--:--" (buffer-string))))
                (when (get-buffer vinyl-menu--buffer-name)
                  (kill-buffer vinyl-menu--buffer-name))))
            (vinyl/pause)
            (vinyl-test--settle)
            (should (eq (vinyl-test--property "pause") t))
            (vinyl-test--wait
             (lambda () (string-match-p "Paused: Test track 100%" vinyl--mode-line-string)))
            ;; A forward seek needs actual audio in the memory buffer.
            (vinyl-test--wait
             (lambda ()
               (let ((end (alist-get 'cache-end (vinyl-test--property "demuxer-cache-state"))))
                 (and (numberp end) (> end 10)))))
            (let ((before (vinyl-test--property "time-pos")))
              (vinyl/skip "5s")
              (vinyl-test--settle)
              (vinyl-test--wait
               (lambda () (> (vinyl-test--property "time-pos") (+ before 4))))
              (vinyl/skip "-3s")
              (vinyl-test--settle)
              (vinyl-test--wait
               (lambda () (< (vinyl-test--property "time-pos") (+ before 3)))))
            (vinyl/resume)
            (vinyl-test--settle)
            (should (eq (vinyl-test--property "pause") :false))
            (vinyl-test--wait
             (lambda () (string-match-p "Playing: Test track 100%" vinyl--mode-line-string)))
            ;; Repeated pause/resume with the silence workaround must still
            ;; freeze the track's position, not silently play through it.
            (with-temp-buffer
              (vinyl-menu-mode)
              (dotimes (_ 3)
                (call-interactively (key-binding (kbd "SPC")))
                (vinyl-test--settle)
                (should (eq (vinyl-test--property "pause") t))
                (let ((position (vinyl-test--property "time-pos")))
                  (accept-process-output nil 0.15)
                  (should (< (abs (- (vinyl-test--property "time-pos") position)) 0.05)))
                (call-interactively (key-binding (kbd "SPC")))
                (vinyl-test--settle)
                (should (eq (vinyl-test--property "pause") :false))
                (should (and (numberp vinyl--position) (> vinyl--position 0)))
                (should (and (numberp vinyl--duration) (> vinyl--duration 119)))
                (let ((position vinyl--position))
                  (vinyl-test--wait (lambda () (> vinyl--position position))))
                (vinyl-menu--render)
                (should-not (string-match-p "--:--" (buffer-string)))))
            ;; A completed download must not stop cached playback.
            (vinyl-test--wait
             (lambda () (eq (process-status vinyl--downloader) 'exit)))
            (should (process-live-p vinyl--player))
            (vinyl-test--wait (lambda () (vinyl-cache--complete-p vinyl--entry)))
            (let ((old-player vinyl--player)
                  (old-downloader vinyl--downloader)
                  (old-ipc vinyl--ipc)
                  (old-directory vinyl--directory))
              ;; The recent picker must use local playback even if download
              ;; dependencies are unavailable, and update the play timestamp.
              (let ((metadata (vinyl-cache--metadata vinyl--entry)))
                (setf (alist-get 'url metadata)
                      "https://www.youtube.com/watch?v=JA8rNFTpIdo&si=tracking"
                      (alist-get 'last_played metadata) 1)
                (vinyl-cache--write (expand-file-name "metadata.json" vinyl--entry) metadata))
              (let ((vinyl-ytdlp-program "vinyl-nonexistent-downloader")
                    (vinyl-python-program "vinyl-nonexistent-python"))
                (cl-letf (((symbol-function 'completing-read)
                           (lambda (_prompt table &rest _)
                             (car (all-completions "" table)))))
                  (vinyl/recent)))
              (should (> (alist-get 'last_played (vinyl-cache--metadata vinyl--entry)) 1))
              (should-not vinyl--downloader)
              (should-not vinyl--relay)
              (should (equal vinyl--title "Test track 100%"))
              (with-temp-buffer
                (insert-file-contents (expand-file-name "attempts" vinyl--entry))
                (should (equal (buffer-string) "0\n")))
              (should-not (process-live-p old-player))
              (should-not (process-live-p old-downloader))
              (should-not (process-live-p old-ipc))
              (should-not (file-exists-p old-directory))
              (vinyl-test--wait
               (lambda () (and vinyl--ipc (process-live-p vinyl--ipc))))
              ;; A late sentinel from the old player cannot stop the new one.
              (vinyl--player-sentinel old-player "killed\n")
              (should (process-live-p vinyl--player))
              (vinyl-test--wait
               (lambda () (eq (vinyl-test--property "seekable") t)))
              (vinyl/skip "1m 20s")
              (vinyl-test--settle)
              (vinyl-test--wait
               (lambda () (> (vinyl-test--property "time-pos") 79))))
            (let ((session-directory vinyl--directory))
              (delete-process vinyl--player)
              (vinyl-test--wait (lambda () (null vinyl--player)))
              (should-not vinyl--downloader)
              (should-not vinyl--ipc)
              (should-not (file-exists-p session-directory))))
        (vinyl--cleanup)
        (delete-directory directory t)))))

(ert-deftest vinyl-integration-download-failure-cleans-session ()
  (skip-unless (and (executable-find "mpv") (executable-find "mkfifo")))
  (vinyl-test--isolated
    (let ((fake-ytdlp (make-temp-file "/tmp/vinyl-failure-"))
          (vinyl-mpv-arguments '("--ao=null")))
      (unwind-protect
          (progn
            (with-temp-file fake-ytdlp (insert "#!/bin/sh\nexit 42\n"))
            (set-file-modes fake-ytdlp #o700)
            (let ((vinyl-ytdlp-program fake-ytdlp))
              (vinyl/play "https://youtu.be/failure")
              (let ((directory vinyl--directory))
                (vinyl-test--wait (lambda () (null vinyl--player)))
                (should-not vinyl--downloader)
                (should (equal vinyl--mode-line-string ""))
                (should-not (file-exists-p directory)))))
        (delete-file fake-ytdlp)))))

(ert-deftest vinyl-cache-normalizes-youtube-urls ()
  (dolist (url '("https://youtu.be/JA8rNFTpIdo?si=tracking"
                 "https://www.youtube.com/watch?v=JA8rNFTpIdo&t=30"
                 "https://music.youtube.com/watch?v=JA8rNFTpIdo"
                 "https://m.youtube.com/shorts/JA8rNFTpIdo"
                 "https://www.youtube-nocookie.com/embed/JA8rNFTpIdo"
                 "https://www.youtube.com/live/JA8rNFTpIdo"))
    (should (equal (vinyl-cache--key url) "youtube/JA8rNFTpIdo")))
  (should (string-prefix-p "other/" (vinyl-cache--key "https://youtube.com.evil/watch?v=JA8rNFTpIdo")))
  (should (string-prefix-p "other/" (vinyl-cache--key "https://youtu.be/../../etc"))))

(ert-deftest vinyl-cache-completion-requires-committed-sized-audio ()
  (vinyl-test--isolated
    (let ((entry (vinyl-cache--entry "https://youtu.be/JA8rNFTpIdo")))
      (make-directory entry t)
      (vinyl-cache--touch entry "https://youtu.be/JA8rNFTpIdo")
      (vinyl-cache--write (expand-file-name "source.json" entry)
                          '((title . "Song") (format_id . "251") (is_live . :json-false)))
      (with-temp-file (expand-file-name "audio.part" entry) (insert "partial"))
      (should-not (vinyl-cache--finish entry))
      (should-not (vinyl-cache--complete-p entry))
      (rename-file (expand-file-name "audio.part" entry) (expand-file-name "audio" entry))
      (should-not (vinyl-cache--complete-p entry))
      (should (vinyl-cache--finish entry))
      (should (vinyl-cache--complete-p entry))
      (with-temp-file (expand-file-name "audio" entry) (insert "truncated"))
      (should-not (vinyl-cache--complete-p entry)))))

(ert-deftest vinyl-cache-never-commits-live-audio ()
  (vinyl-test--isolated
    (let ((entry (vinyl-cache--entry "https://youtu.be/JA8rNFTpIdo")))
      (make-directory entry t)
      (with-temp-file (expand-file-name "audio" entry) (insert "live audio"))
      (vinyl-cache--write (expand-file-name "source.json" entry)
                          '((title . "Live") (is_live . t)))
      (should-not (vinyl-cache--finish entry))
      (should-not (vinyl-cache--complete-p entry)))))

(ert-deftest vinyl-cache-lru-eviction-and-active-lock ()
  (vinyl-test--isolated
    (let ((old (vinyl-cache--entry "https://youtu.be/JA8rNFTpIdo"))
          (recent (vinyl-cache--entry "https://youtu.be/MdmRadVnVlw")))
      (dolist (entry (list old recent))
        (make-directory entry t)
        (with-temp-file (expand-file-name "audio.part" entry) (insert (make-string 500 ?x))))
      (vinyl-cache--write (expand-file-name "metadata.json" old) '((last_played . 1)))
      (vinyl-cache--write (expand-file-name "metadata.json" recent) '((last_played . 2)))
      (let ((vinyl-cache-max-bytes (vinyl-cache--size recent)))
        (should (= (vinyl-cache--prune) 1))
        (should-not (file-exists-p old))
        (should (file-exists-p recent)))
      (vinyl-cache--lock recent)
      (unwind-protect
          (let ((vinyl-cache-max-bytes 0))
            (should (vinyl-cache--locked-p recent))
            (should (= (vinyl-cache--prune t) 0))
            (should (file-exists-p recent)))
        (vinyl-cache--unlock recent))
      (should (= (vinyl-cache--prune t) 1)))))

(ert-deftest vinyl-cache-clear-confirms-and-preserves-active-entry ()
  (vinyl-test--isolated
    (setq vinyl--entry (vinyl-cache--entry "https://youtu.be/JA8rNFTpIdo"))
    (vinyl-cache--lock vinyl--entry)
    (let ((inactive (vinyl-cache--entry "https://youtu.be/MdmRadVnVlw")))
      (make-directory inactive t)
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) nil)))
        (vinyl/cache-clear)
        (should (file-exists-p inactive)))
      (cl-letf (((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
        (vinyl/cache-clear)
        (should-not (file-exists-p inactive))
        (should (file-exists-p vinyl--entry))))))

(ert-deftest vinyl-cache-remove-current-is-deferred ()
  (vinyl-test--isolated
    (setq vinyl--entry (vinyl-cache--entry "https://youtu.be/JA8rNFTpIdo"))
    (vinyl-cache--lock vinyl--entry)
    (let ((entry vinyl--entry))
      (cl-letf (((symbol-function 'vinyl--require-track) #'ignore))
        (vinyl/cache-remove-current))
      (should (file-exists-p entry))
      (vinyl--cleanup)
      (should-not (file-exists-p entry)))))

(ert-deftest vinyl-cache-resume-reuses-format-without-shell ()
  (vinyl-test--isolated
    (let ((entry (vinyl-cache--entry "https://youtu.be/JA8rNFTpIdo")))
      (make-directory entry t)
      (with-temp-file (expand-file-name "audio.part" entry) (insert "partial"))
      (vinyl-cache--write (expand-file-name "source.json" entry) '((format_id . "251")))
      (let* ((url "https://youtu.be/JA8rNFTpIdo?x=1&shell=$(ignored)")
             (command (vinyl--download-command entry url)))
        (should (equal (cadr (member "-f" command)) "251"))
        (should (equal (car (last command)) url))
        (should (member "--continue" command))))))

(ert-deftest vinyl-integration-partial-survives-and-resumes ()
  (skip-unless (and (executable-find "mpv") (executable-find "ffmpeg")
                    (executable-find "mkfifo") (executable-find "python3")))
  (vinyl-test--isolated
    (let* ((directory (make-temp-file "/tmp/vinyl-resume-test-" t))
           (fixture (expand-file-name "fixture.webm" directory))
           (vinyl-ytdlp-program (expand-file-name "yt-dlp" directory))
           (vinyl-mpv-arguments '("--ao=null"))
           (entry (vinyl-cache--entry "https://youtu.be/JA8rNFTpIdo")))
      (unwind-protect
          (progn
            (should (zerop (call-process
                            "ffmpeg" nil nil nil "-v" "error" "-f" "lavfi"
                            "-i" "sine=frequency=440:duration=120"
                            "-c:a" "libopus" fixture)))
            (vinyl-test--fake-downloader vinyl-ytdlp-program fixture)
            (vinyl/play "https://youtu.be/JA8rNFTpIdo")
            (vinyl-test--wait
             (lambda ()
               (let ((attributes (file-attributes (expand-file-name "audio.part" entry))))
                 (and attributes (> (file-attribute-size attributes) 16384)))))
            (let ((old-player vinyl--player)
                  (old-relay vinyl--relay)
                  (old-downloader vinyl--downloader))
              (vinyl/stop)
              (should-not (process-live-p old-player))
              (should-not (process-live-p old-relay))
              (should-not (process-live-p old-downloader)))
            (should (file-exists-p (expand-file-name "audio.part" entry)))
            (should-not (vinyl-cache--complete-p entry))
            (should-not (vinyl-cache--locked-p entry))
            (vinyl/play "https://www.youtube.com/watch?v=JA8rNFTpIdo")
            (vinyl-test--wait (lambda () (vinyl-cache--complete-p entry)))
            (with-temp-buffer
              (insert-file-contents (expand-file-name "attempts" entry))
              (let ((attempts (split-string (buffer-string) "\n" t)))
                (should (equal (car attempts) "0"))
                (should (= (length attempts) 2))
                (should (> (string-to-number (cadr attempts)) 0)))))
        (vinyl--cleanup)
        (delete-directory directory t)))))

(defun vinyl-test--cache-track (id title played &optional partial)
  "Create a dummy cached ID with TITLE and PLAYED timestamp for picker tests."
  (let* ((url (concat "https://youtu.be/" id))
         (entry (vinyl-cache--entry url)))
    (make-directory entry t)
    (with-temp-file (expand-file-name (if partial "audio.part" "audio") entry)
      (insert "dummy audio"))
    (vinyl-cache--write
     (expand-file-name "source.json" entry)
     `((id . ,id) (title . ,title) (format_id . "251") (is_live . :json-false)))
    (vinyl-cache--write
     (expand-file-name "metadata.json" entry)
     `((url . ,url) (title . ,title) (last_played . ,played)
       (complete . ,(if partial :json-false t)) (size . 11)))
    entry))

(ert-deftest vinyl-recent-orders-complete-and-partial-tracks ()
  (vinyl-test--isolated
    (vinyl-test--cache-track "JA8rNFTpIdo" "Old track" 10)
    (let ((partial (vinyl-test--cache-track "MdmRadVnVlw" "Partial title" 30 t)))
      ;; Partial downloads normally only have their title in source.json.
      (let ((metadata (vinyl-cache--metadata partial)))
        (setf (alist-get 'title metadata) nil)
        (vinyl-cache--write (expand-file-name "metadata.json" partial) metadata)))
    (vinyl-test--cache-track "abcdefghijk" nil 20)
    (let ((tracks (vinyl-cache--recent)))
      (should (equal (mapcar (lambda (track) (plist-get track :title)) tracks)
                     '("Partial title" "abcdefghijk" "Old track")))
      (should-not (plist-get (car tracks) :complete))
      (should (plist-get (cadr tracks) :complete)))))

(ert-deftest vinyl-recent-ignores-corrupt-missing-and-unresumable-entries ()
  (vinyl-test--isolated
    (vinyl-test--cache-track "JA8rNFTpIdo" "Good" 10)
    (let ((bad (vinyl-test--cache-track "MdmRadVnVlw" "Bad JSON" 20))
          (missing (vinyl-test--cache-track "abcdefghijk" "Missing audio" 30))
          (partial (vinyl-test--cache-track "lmnopqrstuv" "No format" 40 t))
          (wrong-url (vinyl-test--cache-track "12345678901" "Wrong URL" 50)))
      (with-temp-file (expand-file-name "metadata.json" bad) (insert "invalid"))
      (delete-file (expand-file-name "audio" missing))
      (delete-file (expand-file-name "source.json" partial))
      (let ((metadata (vinyl-cache--metadata wrong-url)))
        (setf (alist-get 'url metadata) "https://youtu.be/JA8rNFTpIdo")
        (vinyl-cache--write (expand-file-name "metadata.json" wrong-url) metadata))
      (should (equal (mapcar (lambda (track) (plist-get track :title)) (vinyl-cache--recent))
                     '("Good"))))))

(ert-deftest vinyl-recent-completion-metadata-selection-and-duplicates ()
  (vinyl-test--isolated
    (vinyl-test--cache-track "JA8rNFTpIdo" "Same title" 10)
    (vinyl-test--cache-track "MdmRadVnVlw" "Same title" 20 t)
    (let ((completion-styles '(basic)) selected)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table _predicate require-match &rest _)
                   (should require-match)
                   (should (equal completion-styles '(basic)))
                   (let* ((metadata (completion-metadata "" table nil))
                          (candidates (all-completions "" table))
                          (annotate (completion-metadata-get metadata 'annotation-function)))
                     (should (eq (completion-metadata-get metadata 'category) 'vinyl-track))
                     (should (eq (completion-metadata-get metadata 'display-sort-function) 'identity))
                     (should (eq (completion-metadata-get metadata 'cycle-sort-function) 'identity))
                     (should (equal candidates '("Same title [youtube/MdmRadVnVlw]"
                                                 "Same title [youtube/JA8rNFTpIdo]")))
                     (should (string-match-p "partial" (funcall annotate (car candidates))))
                     (should (string-match-p "cached" (funcall annotate (cadr candidates))))
                     (cadr candidates))))
                ((symbol-function 'vinyl/play) (lambda (url) (setq selected url))))
        (vinyl/recent))
      (should (equal selected "https://youtu.be/JA8rNFTpIdo")))))

(ert-deftest vinyl-recent-empty-cache-does-not-prompt-or-play ()
  (vinyl-test--isolated
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (ert-fail "Unexpected prompt")))
              ((symbol-function 'vinyl/play) (lambda (&rest _) (ert-fail "Unexpected play"))))
      (should-error (vinyl/recent) :type 'user-error))))

(ert-deftest vinyl-recent-cancel-preserves-playback ()
  (vinyl-test--isolated
    (vinyl-test--cache-track "JA8rNFTpIdo" "Song" 10)
    (setq vinyl--url "https://youtu.be/current" vinyl--paused t)
    (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) (signal 'quit nil)))
              ((symbol-function 'vinyl/play) (lambda (&rest _) (ert-fail "Unexpected play"))))
      (should (eq (condition-case nil (progn (vinyl/recent) 'returned) (quit 'cancelled))
                  'cancelled)))
    (should (equal vinyl--url "https://youtu.be/current"))
    (should vinyl--paused)))

(ert-deftest vinyl-recent-revalidates-before-replacing-track ()
  (vinyl-test--isolated
    (let ((entry (vinyl-test--cache-track "JA8rNFTpIdo" "Song" 10)))
      (setq vinyl--url "https://youtu.be/current")
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_prompt table &rest _)
                   (let ((choice (car (all-completions "" table))))
                     (delete-directory entry t)
                     choice)))
                ((symbol-function 'vinyl/play) (lambda (&rest _) (ert-fail "Unexpected play"))))
        (should-error (vinyl/recent) :type 'user-error))
      (should (equal vinyl--url "https://youtu.be/current")))))

(ert-deftest vinyl-recent-annotates-relative-last-played-time ()
  (cl-letf (((symbol-function 'float-time) (lambda (&rest _) 2000000)))
    (dolist (case '((10 . "just now") (120 . "2m ago") (7200 . "2h ago")
                    (90000 . "yesterday") (270000 . "3d ago")))
      (should (string-match-p
               (cdr case)
               (vinyl--recent-annotation
                (list :complete t :last-played (- 2000000 (car case)))))))
    (should (string-match-p "unknown last play"
                            (vinyl--recent-annotation '(:complete nil :last-played 0))))))

(ert-deftest vinyl-recent-is-bound-under-leader-v-r ()
  ;; Check the actual Doom map declaration without loading Doom or rebinding
  ;; the running Emacs.  read parses the same form that map! will receive.
  (with-temp-buffer
    (insert-file-contents (expand-file-name "config.el" vinyl--module-directory))
    (goto-char (point-min))
    (let (mapping)
      (condition-case nil
          (while t
            (let ((form (read (current-buffer))))
              (when (eq (car-safe form) 'map!) (setq mapping form))))
        (end-of-file nil))
      (let* ((prefix (nth 2 mapping))
             (binding (member "r" prefix)))
        (should (equal (cadr prefix) '("v" . "vinyl")))
        (should (equal (cadr binding) '(function vinyl/recent)))))))

(ert-deftest vinyl-reload-refreshes-cache-before-player ()
  (with-temp-buffer
    (insert-file-contents (expand-file-name "config.el" vinyl--module-directory))
    (goto-char (point-min))
    (let (loads)
      (condition-case nil
          (while t
            (let ((form (read (current-buffer))))
              (when (eq (car-safe form) 'load!)
                (push (cadr form) loads))))
        (end-of-file nil))
      (should (equal (nreverse loads) '("vinyl-cache" "vinyl" "vinyl-menu"))))))

(ert-deftest vinyl-duration-parses-signed-units-and-decimals ()
  (dolist (case '(("5" . 5) ("-10" . -10) ("+2m" . 120)
                  ("1h 35m" . 5700) ("1h35m" . 5700)
                  ("-32m 30s" . -1950) ("32m 30s" . 1950)
                  ("  - 32M 30S  " . -1950) ("1 h 35 m" . 5700)
                  ("1.5m" . 90.0) ("-.5m" . -30.0)
                  (".25h 30.5s" . 930.5) ("-0.5" . -0.5)
                  ("30s1h" . 3630) ("90m" . 5400)
                  ("1h 2m 3s" . 3723) ("0h0m0s" . 0)))
    (ert-info ((format "Duration: %S" (car case)))
      (should (= (vinyl--parse-duration (car case)) (cdr case))))))

(ert-deftest vinyl-duration-rejects-invalid-and-ambiguous-input ()
  (dolist (input '("" " " "-" "+" "1:35" "-00:30" "1h -5m" "1h+5m"
                   "--2m" "2m3m" "1h 2H" "1ms" "1h banana" "1h 35"
                   "1.2.3s" "1e3s" "NaN" "1d" "1/2h" nil 5))
    (ert-info ((format "Invalid duration: %S" input))
      (should-error (vinyl--parse-duration input) :type 'user-error))))

(ert-deftest vinyl-skip-reads-duration-and-only-sends-valid-seeks ()
  (let (commands)
    (cl-letf (((symbol-function 'vinyl--require-track) #'ignore)
              ((symbol-function 'read-string) (lambda (&rest _) "-32m 30s"))
              ((symbol-function 'vinyl--send)
               (lambda (command _label) (push command commands))))
      (call-interactively #'vinyl/skip)
      (vinyl/skip "1h 35m")
      (dolist (invalid '("1:35" "1h -5m" "2m 3m" "garbage"))
        (should-error (vinyl/skip invalid) :type 'user-error)))
    (should (equal (nreverse commands)
                   '(("seek" -1950 "relative+exact")
                     ("seek" 5700 "relative+exact"))))))

(ert-deftest vinyl-menu-record-frame ()
  (let ((frame (vinyl-menu--record 0.6)))
    (should (= (length frame) 17))
    (should (cl-every (lambda (line) (= (length line) 33)) frame))
    (should (string-match-p "O" (mapconcat #'identity frame "\n")))
    (should-not (equal frame (vinyl-menu--record 1.4)))))

(ert-deftest vinyl-menu-record-restrained-palette ()
  (dolist (arm '(0.0 0.5 1.0))
    (let ((rows (vinyl-menu--record 0.6 arm)) faces)
      (dolist (row rows)
        (should (= (string-width row) 33))
        (dotimes (index (length row))
          (let ((face (get-text-property index 'face row)))
            (when face (cl-pushnew face faces)))))
      (should (equal (sort faces #'string-lessp)
                     '(vinyl-menu-record vinyl-menu-record-highlight
                       vinyl-menu-record-label)))
      ;; Metal stays neutral, even when the arm crosses the colored label.
      (should (eq (get-text-property 31 'face (car rows))
                  'vinyl-menu-record-highlight)))))

(ert-deftest vinyl-menu-information-and-progress-colors ()
  (dolist (case '((0 "Now playing" vinyl-menu-heading)
                  (2 "Title" vinyl-menu-title)
                  (3 "Artist" vinyl-menu-muted)
                  (5 "Playing" vinyl-menu-playing)
                  (7 "01:32 / 05:40" vinyl-menu-muted)
                  (10 "SPC       Pause" vinyl-menu-key)))
    (let ((text (vinyl-menu--style-row (copy-sequence (nth 1 case))
                                      (car case) 'vinyl-menu-playing)))
      (should (equal text (nth 1 case)))
      (should (eq (get-text-property 0 'face text) (nth 2 case)))))
  (should (eq (get-text-property
               0 'face (vinyl-menu--style-row "Paused" 5 'vinyl-menu-waiting))
              'vinyl-menu-waiting))
  (let ((bar (vinyl-menu--style-row (vinyl-menu--progress 50 100 5)
                                    8 'vinyl-menu-playing)))
    (should (equal bar "━━●━━"))
    (should (eq (get-text-property 0 'face bar) 'vinyl-menu-progress))
    (should (eq (get-text-property 2 'face bar) 'vinyl-menu-record-label))
    (should (eq (get-text-property 4 'face bar) 'vinyl-menu-progress)))
  (let ((bar (vinyl-menu--style-row (vinyl-menu--progress nil nil 5)
                                    8 'vinyl-menu-muted)))
    (should (eq (get-text-property 0 'face bar) 'vinyl-menu-progress)))
  (should (equal (face-attribute 'vinyl-menu-progress :foreground nil t) "#ffffff"))
  (should (equal (face-attribute 'vinyl-menu-title :foreground nil t) "#ffffff"))
  (should (eq (face-attribute 'vinyl-menu-playing :inherit) 'vinyl-menu-record-label)))

(ert-deftest vinyl-menu-time-and-progress ()
  (should (equal (vinyl-menu--time nil) "--:--"))
  (should (equal (vinyl-menu--time 92.9) "01:32"))
  (should (equal (vinyl-menu--time 3661) "1:01:01"))
  (should (equal (vinyl-menu--time -2) "00:00"))
  (should (equal (vinyl-menu--progress nil nil 5) "━━━━━"))
  (should (equal (vinyl-menu--progress 0 0 5) "━━━━━"))
  (should (equal (vinyl-menu--progress 50 100 5) "━━●━━"))
  (should (equal (vinyl-menu--progress -10 100 5) "●━━━━"))
  (should (equal (vinyl-menu--progress 150 100 5) "━━━━●")))

(ert-deftest vinyl-menu-progress-events-ignore-old-session ()
  (vinyl-test--isolated
    (let ((vinyl--ipc 'current))
      (vinyl--handle-event 'old '((event . "property-change")
                                 (name . "time-pos") (data . 92)))
      (should-not vinyl--position)
      (vinyl--handle-event 'current '((event . "property-change")
                                     (name . "time-pos") (data . 92)))
      (vinyl--handle-event 'current '((event . "property-change")
                                     (name . "duration") (data . 340)))
      (should (= vinyl--position 92))
      (should (= vinyl--duration 340))
      (vinyl--handle-event 'current '((event . "property-change")
                                     (name . "duration")))
      (should (= vinyl--duration 340)))
    (setq vinyl--artist "An artist")
    (vinyl--cleanup)
    (should-not vinyl--position)
    (should-not vinyl--duration)
    (should-not vinyl--artist)))

(ert-deftest vinyl-menu-layout-and-controls ()
  (vinyl-test--isolated
    (with-temp-buffer
      (vinyl-menu-mode)
      (vinyl-menu--render)
      (should buffer-read-only)
      (should-not (buffer-modified-p))
      (should (string-match-p "No track playing" (buffer-string)))
      (should (string-match-p "Stopped" (buffer-string)))
      (should-not (string-match-p "VINYL" (buffer-string)))
      (should (eq (key-binding (kbd "SPC")) #'vinyl/toggle-pause))
      (should (eq (key-binding (kbd "s")) #'vinyl/skip))
      (should (eq (key-binding (kbd "r")) #'vinyl/recent))
      (should (string-match-p "r[[:space:]]+Recent tracks" (buffer-string)))
      (should (eq (key-binding (kbd "x")) #'vinyl/stop))
      (should (eq (key-binding (kbd "q")) #'vinyl-menu--quit))
      (let (seeks)
        (cl-letf (((symbol-function 'vinyl/skip) (lambda (text) (push text seeks))))
          (call-interactively (key-binding (kbd "<left>")))
          (call-interactively (key-binding (kbd "<right>"))))
        (should (equal (nreverse seeks) '("-10s" "10s")))))))

(ert-deftest vinyl-menu-animation-freezes-when-idle-and-arm-parked ()
  (vinyl-test--isolated
    (let ((player (make-pipe-process :name "vinyl-menu-test" :noquery t)))
      (unwind-protect
          (with-temp-buffer
            (vinyl-menu-mode)
            (setq vinyl--player player vinyl--title "A favourite song"
                  vinyl--artist "Artist / channel" vinyl--url "https://example.com/song"
                  vinyl--position 92 vinyl--duration 340)
            (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                      ((symbol-function 'float-time) (lambda (&rest _) 10.0)))
              (setq vinyl-menu--last-time 9.9)
              (let ((before vinyl-menu--angle))
                (vinyl-menu--tick (current-buffer))
                (should (/= before vinyl-menu--angle)))
              (should (string-match-p "A favourite song" (buffer-string)))
              (should (string-match-p "Artist / channel" (buffer-string)))
              (should (string-match-p "01:32 / 05:40" (buffer-string)))
              ;; Record is to the right of the information column.
              (goto-char (point-min))
              (let ((case-fold-search nil)) (search-forward "O"))
              (should (> (current-column) 36))
              (dolist (state '(paused loading stopped))
                (setq vinyl--paused (eq state 'paused)
                      vinyl--loading (eq state 'loading)
                      vinyl--player (unless (eq state 'stopped) player)
                      vinyl-menu--arm 0.0
                      vinyl-menu--last-time 9.9)
                (let ((before vinyl-menu--angle))
                  (vinyl-menu--tick (current-buffer))
                  (should (= before vinyl-menu--angle))))))
        (delete-process player)))))

(ert-deftest vinyl-menu-timer-stops-when-hidden-or-killed ()
  ;; Unlike with-temp-buffer, this buffer runs its kill-buffer-hook.
  (let ((buffer (generate-new-buffer "*vinyl-menu-timer-test*")))
    (unwind-protect
        (with-current-buffer buffer
          (vinyl-menu-mode)
          (setq vinyl-menu--timer (run-at-time 60 60 #'ignore))
          (let ((timer vinyl-menu--timer))
            (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) nil)))
              (vinyl-menu--tick buffer))
            (should-not vinyl-menu--timer)
            (should-not (memq timer timer-list)))
          (setq vinyl-menu--timer (run-at-time 60 60 #'ignore))
          (let ((timer vinyl-menu--timer))
            (kill-buffer buffer)
            (should-not (memq timer timer-list))))
      (when (buffer-live-p buffer) (kill-buffer buffer)))))

(ert-deftest vinyl-menu-open-reuse-quit-preserves-playback ()
  (vinyl-test--isolated
    (let ((vinyl-menu--buffer-name "*vinyl-menu-test*")
          (vinyl-menu-frame-rate 20))
      (unwind-protect
          (save-window-excursion
            (setq vinyl--url "https://example.com/song")
            (vinyl/menu)
            (let* ((buffer (current-buffer))
                   (timer vinyl-menu--timer))
              (should (derived-mode-p 'vinyl-menu-mode))
              (should (timerp timer))
              (should (= (timer--repeat-delay timer) 0.05))
              (vinyl/menu)
              (should (eq buffer (current-buffer)))
              (should-not (memq timer timer-list))
              (vinyl-menu--quit)
              (should (equal vinyl--url "https://example.com/song"))
              (with-current-buffer buffer (should-not vinyl-menu--timer))
              (vinyl/menu)
              (should (eq buffer (current-buffer)))
              (should (timerp vinyl-menu--timer))))
        (when (get-buffer vinyl-menu--buffer-name)
          (kill-buffer vinyl-menu--buffer-name))))))

(ert-deftest vinyl-menu-is-bound-under-leader-v-v ()
  (with-temp-buffer
    (insert-file-contents (expand-file-name "config.el" vinyl--module-directory))
    (goto-char (point-min))
    (let (mapping)
      (condition-case nil
          (while t
            (let ((form (read (current-buffer))))
              (when (eq (car-safe form) 'map!) (setq mapping form))))
        (end-of-file nil))
      (let ((binding (member "v" (nth 2 mapping))))
        (should (equal (cadr binding) '(function vinyl/menu)))))))

(ert-deftest vinyl-menu-long-text-scrolls-within-display-width ()
  (dolist (text (list (make-string 120 ?a) (make-string 40 ?界)
                     "A long title 🎵 with tabs\tand newlines\nthat should scroll"))
    (should (string-suffix-p "..." (vinyl-menu--text text 20)))
    (dolist (width '(1 2 3 20 33))
      (should (<= (string-width (vinyl-menu--text text width)) width))
      (dolist (elapsed '(0 1 1.8 3 10 100))
        (should (<= (string-width (vinyl-menu--text text width elapsed)) width)))))
  (let ((title "abcdefghijklmnopqrstuvwxyz"))
    (should (equal (vinyl-menu--text title 10 0) "abcdefg..."))
    (should (equal (vinyl-menu--text title 10 1.4) "abcdefg..."))
    (should (equal (vinyl-menu--text title 10 2.5) "fghijklmno"))
    (should (equal (vinyl-menu--text title 10 5) "qrstuvwxyz"))))

(ert-deftest vinyl-menu-long-titles-never-displace-record ()
  (vinyl-test--isolated
    (setq vinyl--player (make-pipe-process :name "vinyl-menu-columns" :noquery t)
          vinyl--title (concat (make-string 50 ?界) (make-string 100 ?a))
          vinyl--artist (make-string 150 ?b))
    (with-temp-buffer
      (vinyl-menu-mode)
      (should (eq buffer-face-mode-face 'fixed-pitch))
      (dolist (body-width '(70 55))
        (dolist (now '(0.0 2.0 10.0 100.0))
          (cl-letf (((symbol-function 'get-buffer-window)
                     (lambda (&rest _) (selected-window)))
                    ((symbol-function 'window-body-width)
                     (lambda (&rest _) body-width))
                    ((symbol-function 'float-time) (lambda (&rest _) now)))
            (vinyl-menu--render))
          (goto-char (point-min))
          (forward-line 1)
          (dolist (right (vinyl-menu--record vinyl-menu--angle))
            (let ((line (buffer-substring (line-beginning-position) (line-end-position))))
              (should (= (string-width line) body-width))
              (should (equal (truncate-string-to-width line body-width (- body-width 33))
                             right)))
            (forward-line 1)))))))

(ert-deftest vinyl-menu-progress-survives-transient-pause-notifications ()
  (vinyl-test--isolated
    (let ((vinyl--ipc 'current))
      (setq vinyl--position 92 vinyl--duration 340)
      (dolist (paused '(t :json-false))
        (vinyl--handle-event 'current `((event . "property-change")
                                       (name . "pause") (data . ,paused)))
        (dolist (property '("time-pos" "duration"))
          (dolist (data '(nil :null :json-false))
            (vinyl--handle-event 'current `((event . "property-change")
                                           (name . ,property) (data . ,data)))))
        (vinyl--handle-event 'current '((event . "property-change")
                                       (name . "duration") (data . 0)))
        (should (= vinyl--position 92))
        (should (= vinyl--duration 340)))
      ;; Subsequent real updates, including seeking back to zero, still work.
      (dolist (position '(93 0))
        (vinyl--handle-event 'current `((event . "property-change")
                                       (name . "time-pos") (data . ,position)))
        (should (= vinyl--position position)))
      (vinyl--cleanup)
      (should-not vinyl--position)
      (should-not vinyl--duration))))

(ert-deftest vinyl-menu-upgrades-progress-observers-only-once ()
  (vinyl-test--isolated
    (setq vinyl--player (make-pipe-process :name "vinyl-observer-player" :noquery t)
          vinyl--ipc (make-pipe-process :name "vinyl-observer-ipc" :noquery t))
    (let (commands)
      (cl-letf (((symbol-function 'vinyl--send)
                 (lambda (command _label) (push command commands))))
        (vinyl--observe-progress)
        (vinyl--observe-progress))
      (should (process-get vinyl--ipc 'vinyl-progress-observed))
      (should (equal (nreverse commands)
                     '(("unobserve_property" 2)
                       ("unobserve_property" 3)
                       ("observe_property" 2 "duration")
                       ("observe_property" 3 "time-pos")))))))

(ert-deftest vinyl-menu-clips-styled-title-by-actual-pixel-width ()
  ;; Styled Unicode letters count as one column but can use wider glyphs
  ;; from a fallback font.  Model those glyphs as twice the ASCII width.
  (cl-letf (((symbol-function 'string-pixel-width)
             (lambda (text &optional _buffer)
               (cl-loop for char across text sum (if (> char #xffff) 20 10)))))
    (let* ((title "𝒑𝒍𝒂𝒚𝒍𝒊𝒔𝒕 | Vinyl Jazz Hiphop | TOKYO")
           (initial (vinyl-menu--text title 29 0))
           (clipped (vinyl-menu--clip-pixels initial 290)))
      (should (string-suffix-p "..." initial))
      (should (string-suffix-p "..." clipped))
      (should (<= (string-pixel-width clipped) 290))
      (should (< (length clipped) (length initial))))
    (should (equal (vinyl-menu--clip-pixels "Short title" 290) "Short title"))))

(ert-deftest vinyl-menu-tonearm-frames-stay-within-record-area ()
  (let ((parked (vinyl-menu--record 0.6 0.0))
        (lowered (vinyl-menu--record 0.6 1.0)))
    (should (string-match-p (regexp-quote "[^]") (mapconcat #'identity parked "\n")))
    (should (string-match-p (regexp-quote "[v]") (mapconcat #'identity lowered "\n")))
    (should-not (equal parked lowered))
    (should (equal (nth 1 parked) (nth 1 lowered)))
    (should (equal parked (vinyl-menu--record 0.6 -1)))
    (should (equal lowered (vinyl-menu--record 0.6 2))))
  (dolist (arm '(0.0 0.1 0.25 0.5 0.75 0.9 1.0))
    (let ((rows (vinyl-menu--record 0.6 arm)))
      (should (= (length rows) 17))
      (should (cl-every (lambda (row) (= (string-width row) 33)) rows)))))

(ert-deftest vinyl-menu-tonearm-drops-and-parks-with-playback ()
  (vinyl-test--isolated
    (let ((player (make-pipe-process :name "vinyl-tonearm-test" :noquery t))
          (now 10.0))
      (unwind-protect
          (with-temp-buffer
            (vinyl-menu-mode)
            (setq vinyl--player player vinyl-menu--last-time 9.8)
            (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                      ((symbol-function 'float-time) (lambda (&rest _) now)))
              (vinyl-menu--tick (current-buffer))
              (should (< 0 vinyl-menu--arm 1))
              (setq now (+ now 0.5))
              (vinyl-menu--tick (current-buffer))
              (should (= vinyl-menu--arm 1))
              (should (string-match-p (regexp-quote "[v]") (buffer-string)))
              (dolist (state '(loading stopped))
                (setq vinyl--player (unless (eq state 'stopped) player)
                      vinyl--paused (eq state 'paused)
                      vinyl--loading (eq state 'loading)
                      vinyl-menu--arm 1.0
                      now (+ now 0.1))
                (let ((angle vinyl-menu--angle))
                  (vinyl-menu--tick (current-buffer))
                  (should (/= angle vinyl-menu--angle)))
                (should (< 0 vinyl-menu--arm 1))
                (should (string-match-p (regexp-quote "[^]") (buffer-string)))
                (setq now (+ now 0.6))
                (vinyl-menu--tick (current-buffer))
                (should (= vinyl-menu--arm 0)))))
        (delete-process player)))))

(ert-deftest vinyl-menu-pause-waits-one-second-and-spins-after-parking ()
  (vinyl-test--isolated
    (setq vinyl--player (make-pipe-process :name "vinyl-arm-delay" :noquery t)
          vinyl--paused t)
    (with-temp-buffer
      (vinyl-menu-mode)
      (setq vinyl-menu--arm 1.0 vinyl-menu--last-time 9.9)
      (let ((now 10.0))
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) t))
                  ((symbol-function 'float-time) (lambda (&rest _) now)))
          (let ((angle vinyl-menu--angle))
            (dolist (time '(10.0 10.5 10.9 11.0))
              (setq now time)
              (vinyl-menu--tick (current-buffer))
              (should (= vinyl-menu--arm 1.0))
              (should (/= vinyl-menu--angle angle))
              (setq angle vinyl-menu--angle)))
          (setq now 11.1)
          (let ((angle vinyl-menu--angle))
            (vinyl-menu--tick (current-buffer))
            (should (/= vinyl-menu--angle angle)))
          (should (< 0 vinyl-menu--arm 1))
          (setq now 11.6)
          (vinyl-menu--tick (current-buffer))
          (should (= vinyl-menu--arm 0))
          (should (= vinyl-menu--spin-until (+ now 1)))
          (dolist (time '(11.8 12.5))
            (let ((angle vinyl-menu--angle))
              (setq now time)
              (vinyl-menu--tick (current-buffer))
              (should (= vinyl-menu--arm 0))
              (should (/= vinyl-menu--angle angle))))
          (let ((angle vinyl-menu--angle))
            (setq now 12.7)
            (vinyl-menu--tick (current-buffer))
            (should (= vinyl-menu--angle angle))
            (should-not vinyl-menu--spin-until))
          ;; Resume during the next hold, then pause again: start a fresh wait.
          (setq vinyl--paused nil now 14.2)
          (vinyl-menu--tick (current-buffer))
          (should (= vinyl-menu--arm 1))
          (should-not vinyl-menu--paused-at)
          (setq vinyl--paused t now 14.3)
          (vinyl-menu--tick (current-buffer))
          (setq vinyl--paused nil now 15.0)
          (vinyl-menu--tick (current-buffer))
          (should (= vinyl-menu--arm 1))
          (should-not vinyl-menu--paused-at)
          (setq vinyl--paused t now 16.0)
          (vinyl-menu--tick (current-buffer))
          (setq now 16.8)
          (vinyl-menu--tick (current-buffer))
          (should (= vinyl-menu--arm 1))
          ;; Stopping bypasses an outstanding pause hold.
          (delete-process vinyl--player)
          (setq now 16.9)
          (vinyl-menu--tick (current-buffer))
          (should-not vinyl-menu--paused-at)
          (should (< vinyl-menu--arm 1)))))))

(ert-deftest vinyl-menu-rejects-invalid-frame-rates ()
  (dolist (rate '(0 -10 1.5 nil "10"))
    (let ((vinyl-menu-frame-rate rate))
      (should-error (vinyl/menu) :type 'user-error))))

;;; tests.el ends here
