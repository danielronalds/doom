;;; private/github-dashboard/config.el -*- lexical-binding: t; -*-

(load! "github-dashboard")

(after! evil
  (evil-set-initial-state 'github-dashboard-mode 'motion)
  ;; Evil's motion-state bindings would otherwise shadow the mode map.
  (evil-define-key '(normal motion) github-dashboard-mode-map
    (kbd "RET") #'github-dashboard-open
    "j" #'github-dashboard-next-item
    "k" #'github-dashboard-previous-item
    (kbd "C-u") #'github-dashboard-jump-up
    (kbd "C-d") #'github-dashboard-jump-down
    (kbd "TAB") #'github-dashboard-toggle-expand
    (kbd "yy") #'github-dashboard-yank-url
    (kbd "yt") #'github-dashboard-yank-title
    (kbd "yi") #'github-dashboard-yank-id
    "r" #'github-dashboard-refresh))

(add-hook! 'doom-after-modules-config-hook
  (map! :leader
        :desc "Open GitHub Dashboard" "g h" #'github/dashboard))
