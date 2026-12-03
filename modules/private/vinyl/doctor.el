;;; private/vinyl/doctor.el -*- lexical-binding: t; -*-

(dolist (program '("mpv" "yt-dlp" "mkfifo" "python3"))
  (unless (executable-find program)
    (warn! "Vinyl requires %s on Emacs's exec-path" program)))
