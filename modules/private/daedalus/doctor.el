;;; private/daedalus/doctor.el -*- lexical-binding: t; -*-

;; TODO: Only rely on agent-shell being installed, not on the :private
;; agent-shell module being enabled.
(unless (modulep! :private agent-shell)
  (warn! "Daedalus requires the :private agent-shell module to be enabled"))
