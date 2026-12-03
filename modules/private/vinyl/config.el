;;; private/vinyl/config.el -*- lexical-binding: t; -*-

;; Reload the helpers too: `require' in vinyl.el skips an already loaded feature.
(load! "vinyl-cache")
(load! "vinyl")
(load! "vinyl-menu")

(set-popup-rule! "^\\*vinyl-menu\\*$"
  :size 20 :side 'bottom :select t :quit t :modeline nil)

(setq vinyl-menu-frame-rate 8)

(after! evil
  (evil-set-initial-state 'vinyl-menu-mode 'emacs))

(map! :leader
      (:prefix ("v" . "vinyl")
       :desc "Playback menu" "v" #'vinyl/menu
       :desc "Play link or URL" "p" #'vinyl/play
       :desc "Skip signed duration" "s" #'vinyl/skip
       :desc "Toggle play/pause" "SPC" #'vinyl/toggle-pause
       :desc "Pick recent cached track" "r" #'vinyl/recent
       :desc "Stop and close player" "x" #'vinyl/stop
       (:prefix ("c" . "cache")
        :desc "Clear inactive cached tracks" "c" #'vinyl/cache-clear
        :desc "Remove current track when stopped" "r" #'vinyl/cache-remove-current)))
