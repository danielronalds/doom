;;; private/github-dashboard/doctor.el -*- lexical-binding: t; -*-

(unless (executable-find "gh")
  (warn! "Couldn't find gh. Install GitHub CLI: https://cli.github.com/; then authenticate with: gh auth login"))
