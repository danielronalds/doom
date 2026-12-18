;;; private/daedalus/config.el -*- lexical-binding: t; -*-

(load! "daedalus")

(after! evil
  (evil-set-initial-state 'daedalus-mode 'motion)
  ;; Evil's motion-state bindings would otherwise shadow the mode map.
  (evil-define-key '(normal motion) daedalus-mode-map
    (kbd "RET") #'daedalus-open-agent
    (kbd "<return>") #'daedalus-open-agent
    "j" #'daedalus-next-block
    "k" #'daedalus-previous-block
    (kbd "<down>") #'daedalus-next-block
    (kbd "<up>") #'daedalus-previous-block
    "gg" #'daedalus-first-block
    "G" #'daedalus-last-block
    "o" #'daedalus-open-workspace
    "r" #'daedalus-rename-session
    "R" #'daedalus/restore
    "u" #'daedalus-toggle-unread
    "x" #'daedalus-interrupt-agent
    "d" #'daedalus-kill-agent
    "n" #'daedalus/new
    "s" #'daedalus-cycle-sort
    "/" #'daedalus-filter
    (kbd "<escape>") #'daedalus-clear-filter
    (kbd "TAB") #'daedalus-toggle-recent
    (kbd "<tab>") #'daedalus-toggle-recent
    "gr" #'daedalus-refresh
    [mouse-1] #'daedalus--mouse-click
    [down-mouse-1] #'ignore
    [down-mouse-3] #'daedalus--mouse-menu
    [mouse-3] #'ignore))

;; Disable evil-snipe in Daedalus so `s' cycles sort order instead of sniping.
(after! evil-snipe
  (add-to-list 'evil-snipe-disabled-modes 'daedalus-mode))

;; Subscribe to new agent-shell sessions as soon as agent-shell loads.
(after! agent-shell
  (daedalus--attach-hooks))

;; Keep the sidebar out of Doom's popup manager and bind under `SPC a` (agents).
;; Note: avoid repeating `(:prefix ("a" . "agents") ...)', which replaces the
;; prefix keymap created by `:private agent-shell'.
(add-hook! 'doom-after-modules-config-hook
  (map! :leader
        (:prefix ("a d" . "daedalus")
         :desc "Toggle sidebar" "o" #'daedalus/toggle
         :desc "New agent in project" "n" #'daedalus/new
         :desc "Cycle sort order" "s" #'daedalus-cycle-sort
         :desc "Rename session" "r" #'daedalus/rename
         :desc "Next agent" "j" #'daedalus/next-agent
         :desc "Previous agent" "k" #'daedalus/previous-agent)))
