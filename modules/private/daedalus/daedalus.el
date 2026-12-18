;;; daedalus.el --- Sidebar dashboard for agent-shell sessions -*- lexical-binding: t; -*-

;; Daedalus implementation, loaded by private/daedalus/config.el.
;; Displays a Treemacs-style left sidebar showing all running `agent-shell'
;; sessions that belong to a Projectile project, with live status updates via
;; `agent-shell-subscribe-to'.

(require 'cl-lib)
(require 'json)
(require 'map)
(require 'seq)
(require 'subr-x)

(declare-function agent-shell-buffers "agent-shell")
(declare-function agent-shell-status "agent-shell")
(declare-function agent-shell-initialized-p "agent-shell")
(declare-function agent-shell-interrupt "agent-shell")
(declare-function agent-shell-subscribe-to "agent-shell")
(declare-function agent-shell-unsubscribe "agent-shell")
(declare-function agent-shell-select-config "agent-shell")
(declare-function agent-shell--resolved-agent-configs "agent-shell")
(declare-function agent-shell--start "agent-shell")
(declare-function agent-shell--current-shell "agent-shell")
(declare-function agent-shell-cwd "agent-shell-project")
(declare-function agent-shell--new-shell-cwd "agent-shell-project")
(declare-function agent-shell--display-buffer "agent-shell")
(declare-function agent-shell--config-icon "agent-shell")
(declare-function agent-shell--format-buffer-name "agent-shell")
(declare-function agent-shell-get-model-name "agent-shell")
(declare-function agent-shell-viewport--show-buffer "agent-shell-viewport")
(declare-function agent-shell-viewport--shell-buffer "agent-shell-viewport")
(declare-function shell-maker-set-buffer-name "shell-maker")
(declare-function projectile-project-root "projectile")
(declare-function projectile-project-name "projectile")
(declare-function projectile-completing-read "projectile")
(declare-function projectile-relevant-known-projects "projectile")
(declare-function magit-status-setup-buffer "magit-status")
(declare-function +workspace-get "workspaces")
(declare-function +workspace-new "workspaces")
(declare-function +workspace-switch "workspaces")
(declare-function +workspace-list-names "workspaces")
(declare-function persp-parameter "persp-mode")
(declare-function set-persp-parameter "persp-mode")
(declare-function doom-fallback-buffer "doom-lib")
(declare-function nerd-icons-octicon "nerd-icons")
(declare-function nerd-icons-mdicon "nerd-icons")
(declare-function nerd-icons-codicon "nerd-icons")
(declare-function vi-tilde-fringe-mode "vi-tilde-fringe")

(defvar agent-shell--state)
(defvar agent-shell-mode-hook)
(defvar agent-shell-show-config-icons)
(defvar agent-shell-prefer-viewport-interaction)
(defvar project-current-directory-override)
(defvar persp-mode)

;;; Customization & Faces

(defgroup daedalus nil
  "Treemacs-style sidebar dashboard for `agent-shell' sessions."
  :group 'tools
  :prefix "daedalus-")

(defcustom daedalus-width 35
  "Width in columns of the Daedalus sidebar window."
  :type 'integer
  :group 'daedalus)

(defcustom daedalus-window-slot -1
  "Side window slot for Daedalus on the left edge.
Treemacs uses slot 0, so a different slot keeps Daedalus independent."
  :type 'integer
  :group 'daedalus)

(defcustom daedalus-state-file
  (expand-file-name
   "daedalus/sessions.json"
   (or (and (boundp 'doom-cache-dir) doom-cache-dir)
       (getenv "XDG_CACHE_HOME")
       "~/.cache/"))
  "JSON file storing persisted session metadata (nicknames, project, agent)."
  :type 'file
  :group 'daedalus)

(defcustom daedalus-recent-limit 10
  "Maximum number of inactive recent sessions shown in the Recent section."
  :type 'integer
  :group 'daedalus)

(defcustom daedalus-require-session-name t
  "When non-nil, require a non-empty name for new and renamed sessions.
Interactive session creation prompts until a non-empty name is given;
programmatic callers must supply one via `daedalus-start'."
  :type 'boolean
  :group 'daedalus)

(defcustom daedalus-auto-restore t
  "When non-nil, lazily restore previously active sessions on first open.
Sessions marked active in `daedalus-state-file' are resumed in the
background the first time `daedalus/open' is invoked in an Emacs session."
  :type 'boolean
  :group 'daedalus)

(defcustom daedalus-sort-modes '(created status project)
  "Sort orders cycled by `daedalus-cycle-sort'.
Supported symbols:
- `created': order in which sessions were first seen
- `status': blocked, interrupted, unread, busy, then ready
- `project': alphabetical by Projectile project name"
  :type '(repeat (choice (const :tag "Creation order" created)
                         (const :tag "Status priority" status)
                         (const :tag "Project name" project)))
  :group 'daedalus)

(defface daedalus-header
  '((t :inherit bold :height 1.05))
  "Face for the Daedalus header title."
  :group 'daedalus)

(defface daedalus-header-button
  '((t :inherit font-lock-keyword-face :weight medium))
  "Face for interactive controls in the Daedalus header."
  :group 'daedalus)

(defface daedalus-separator
  '((t :inherit shadow))
  "Face for dividers between blocks."
  :group 'daedalus)

(defface daedalus-agent-name
  '((t :inherit bold))
  "Face for the agent name line in a block."
  :group 'daedalus)

(defface daedalus-model
  '((t :inherit font-lock-doc-face :slant italic))
  "Face for the model name inside a block."
  :group 'daedalus)

(defface daedalus-project
  '((t :inherit font-lock-constant-face))
  "Face for the Projectile project name inside a block."
  :group 'daedalus)

(defface daedalus-status-ready
  '((t :inherit success))
  "Face for the `ready' status dot and label."
  :group 'daedalus)

(defface daedalus-status-busy
  '((t :inherit warning))
  "Face for the `busy' status dot and label."
  :group 'daedalus)

(defface daedalus-status-blocked
  '((t :inherit error :weight bold))
  "Face for the `blocked' status dot and label."
  :group 'daedalus)

(defface daedalus-status-interrupted
  '((t :inherit error))
  "Face for the `interrupted' status dot and label (busy/blocked on exit)."
  :group 'daedalus)

(defface daedalus-status-unread
  '((t :inherit font-lock-variable-name-face :weight bold))
  "Face for the `unread' status dot and label (finished while unfocused)."
  :group 'daedalus)

(defface daedalus-selected-block
  '((t :inherit region :extend t))
  "Face applied to the whole currently selected block."
  :group 'daedalus)

(defface daedalus-section-header
  '((t :inherit font-lock-comment-face :weight bold :height 0.95))
  "Face for collapsible section headers such as Recent."
  :group 'daedalus)

(defface daedalus-recent-name
  '((t :inherit shadow :weight semi-bold))
  "Face for session names in the Recent section."
  :group 'daedalus)

(defface daedalus-recent-meta
  '((t :inherit shadow))
  "Face for secondary metadata in the Recent section."
  :group 'daedalus)

(defface daedalus-loading
  '((t :inherit shadow :slant italic))
  "Face for the loading indicator while an agent is initializing."
  :group 'daedalus)

(defface daedalus-empty
  '((t :inherit shadow :slant italic))
  "Face for empty-state text."
  :group 'daedalus)

;;; Constants & State

(defconst daedalus--buffer-name "*Daedalus*")

(defconst daedalus--relevant-events
  '(init-session
    init-finished
    init-model
    prompt-ready
    input-submitted
    tool-call-update
    config-option-update
    permission-request
    permission-response
    turn-complete
    session-restored
    error
    clean-up)
  "`agent-shell-subscribe-to' events that trigger a sidebar refresh.")

(defvar daedalus--sort-order 'project
  "Current sort order for blocks: `created', `status', or `project'.")

(defvar daedalus--creation-seq 0
  "Monotonic counter for recording the creation order of agent-shell buffers.")

(defvar daedalus--creation-order (make-hash-table :test 'eq :weakness 'key)
  "Weak table mapping each `agent-shell' buffer to its sequence number.")

(defvar daedalus--subscriptions (make-hash-table :test 'eq :weakness 'key)
  "Weak table mapping each `agent-shell' buffer to its subscription tokens.")

(defvar daedalus--session-store nil
  "In-memory alist of persisted session records keyed by ACP session ID.
Each entry has the form (SESSION-ID . ALIST), loaded from
`daedalus-state-file'.")

(defvar daedalus--session-store-loaded nil
  "Non-nil once `daedalus--session-store' has been loaded from disk.")

(defvar daedalus--session-store-mtime nil
  "Modification time of `daedalus-state-file' when last loaded or saved.")

(defvar daedalus--buffer-nicknames (make-hash-table :test 'eq :weakness 'key)
  "Weak table mapping `agent-shell' buffers to their active nicknames.")

(defvar daedalus--unread-buffers (make-hash-table :test 'eq :weakness 'key)
  "Weak set of `agent-shell' buffers that finished a turn while unfocused.")

(defvar daedalus--interrupted-buffers (make-hash-table :test 'eq :weakness 'key)
  "Weak set of `agent-shell' buffers that were busy/blocked across a restart.")

(defvar daedalus--auto-restore-buffers (make-hash-table :test 'eq :weakness 'key)
  "Weak set of `agent-shell' buffers currently being auto-restored.")

(defvar daedalus--restored-once nil
  "Non-nil once lazy session restoration has run in this Emacs session.")

(defvar daedalus--exiting nil
  "Non-nil during `kill-emacs-hook' so live sessions remain marked active.")

(defvar daedalus--recent-collapsed nil
  "When non-nil, collapse the Recent sessions section in the sidebar.")

(defvar daedalus--filter nil
  "Active filter query string for the Daedalus sidebar, or nil.")

(defvar daedalus--last-agent-buffer nil
  "Most recently focused `agent-shell' buffer, used to select its card.")

(defvar daedalus--refresh-timer nil
  "Debounce timer for coalescing rapid `agent-shell' event bursts.")

(defvar daedalus--pending-session-name nil
  "Dynamic binding carrying a pre-validated session name into `agent-shell--start'.")

(defvar-local daedalus--block-overlay nil
  "Overlay highlighting the entire currently selected block.")

(defvar-local daedalus--selected-key nil
  "Identity key of the last selected block (buffer or recent session ID).")

;;; Persisted Session Metadata & Nicknames

(defun daedalus--json-read-buffer ()
  "Parse the JSON object in the current buffer into an alist with string keys."
  (let ((parsed (json-parse-buffer
                 :object-type 'hash-table
                 :array-type 'list
                 :null-object nil
                 :false-object nil)))
    (when (hash-table-p parsed)
      (let ((result nil))
        (maphash
         (lambda (sid val)
           (when (and (stringp sid) (hash-table-p val))
             (let ((fields nil))
               (maphash (lambda (k v)
                          (when (stringp k)
                            (push (cons k v) fields)))
                        val)
               (push (cons sid fields) result))))
         parsed)
        result))))

(defun daedalus--state-file-mtime ()
  "Return the modification time of `daedalus-state-file', or nil."
  (when-let* ((attrs (file-attributes daedalus-state-file)))
    (file-attribute-modification-time attrs)))

(defun daedalus--load-session-store (&optional force)
  "Load persisted session records from `daedalus-state-file'.
Reloads from disk when FORCE is non-nil or when the file has changed on
disk since it was last loaded/saved (e.g. by another Emacs instance)."
  (let ((disk-mtime (daedalus--state-file-mtime)))
    (when (or force
              (not daedalus--session-store-loaded)
              (and disk-mtime
                   (not (equal disk-mtime daedalus--session-store-mtime))))
      (setq daedalus--session-store-loaded t)
      (when (file-readable-p daedalus-state-file)
        (condition-case err
            (with-temp-buffer
              (insert-file-contents daedalus-state-file)
              (when-let* ((parsed (daedalus--json-read-buffer)))
                (setq daedalus--session-store parsed
                      daedalus--session-store-mtime disk-mtime)))
          (error
           (message "Daedalus: failed to read %s: %S" daedalus-state-file err))))))
  daedalus--session-store)

(defun daedalus--save-session-store ()
  "Atomically write `daedalus--session-store' as JSON to `daedalus-state-file'."
  (let* ((dir (file-name-directory daedalus-state-file)))
    (unless (file-directory-p dir)
      (make-directory dir t))
    (let ((tmp (make-temp-file (expand-file-name ".sessions-" dir))))
      (unwind-protect
          (progn
            (let ((coding-system-for-write 'utf-8-unix)
                  (json-encoding-pretty-print t))
              (with-temp-file tmp
                (insert (json-encode (or daedalus--session-store
                                         (make-hash-table :test 'equal)))
                        "\n")))
            (rename-file tmp daedalus-state-file t)
            (setq daedalus--session-store-mtime (daedalus--state-file-mtime)))
        (when (file-exists-p tmp)
          (delete-file tmp))))))

(defun daedalus--buffer-session-id (buffer)
  "Return the ACP session ID string for `agent-shell' BUFFER, or nil."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when-let* ((state (and (boundp 'agent-shell--state) agent-shell--state))
                  (sid (or (map-nested-elt state '(:session :id))
                           (map-elt state :resume-session-id))))
        (and (stringp sid) (not (string-empty-p sid)) sid)))))

(defun daedalus--session-record (session-id)
  "Return the persisted alist for SESSION-ID, or nil."
  (when session-id
    (daedalus--load-session-store)
    (cdr (assoc session-id daedalus--session-store))))

(defun daedalus--nickname-for-buffer (buffer)
  "Return the active nickname for BUFFER, checking buffer and persisted store."
  (or (gethash buffer daedalus--buffer-nicknames)
      (when-let* ((sid (daedalus--buffer-session-id buffer))
                  (rec (daedalus--session-record sid))
                  (nick (cdr (assoc "nickname" rec))))
        (and (stringp nick) (not (string-empty-p nick)) nick))))

(defun daedalus--apply-buffer-name (buffer nickname)
  "Rename BUFFER to reflect NICKNAME, or restore default agent-shell name if nil."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((state (and (boundp 'agent-shell--state) agent-shell--state))
             (config (and state (map-elt state :agent-config)))
             (agent-name (or (and config (map-elt config :buffer-name)) "Agent"))
             (proj (daedalus--buffer-project-info buffer))
             (proj-name (or (cdr proj)
                            (file-name-nondirectory
                             (directory-file-name (expand-file-name default-directory)))))
             (target (if (and nickname (not (string-empty-p nickname)))
                         (format "%s @ %s" nickname proj-name)
                       (if (fboundp 'agent-shell--format-buffer-name)
                           (agent-shell--format-buffer-name agent-name proj-name)
                         (format "%s Agent @ %s" agent-name proj-name)))))
        (unless (string= (buffer-name buffer) target)
          (if (fboundp 'shell-maker-set-buffer-name)
              (shell-maker-set-buffer-name buffer target)
            (rename-buffer target t)))))))

(defun daedalus--buffer-status (buffer)
  "Return the Daedalus status symbol for live `agent-shell' BUFFER."
  (let ((raw-status (if (fboundp 'agent-shell-status)
                        (agent-shell-status :shell-buffer buffer)
                      'ready)))
    (cond
     ((and (eq raw-status 'ready)
           (gethash buffer daedalus--interrupted-buffers))
      'interrupted)
     ((and (eq raw-status 'ready)
           (gethash buffer daedalus--unread-buffers))
      'unread)
     (t raw-status))))

(defun daedalus--clear-attention-flags (buffer)
  "Clear transient `unread' and `interrupted' flags on BUFFER.
Return non-nil if any flag was cleared."
  (let ((had-unread (gethash buffer daedalus--unread-buffers))
        (had-interrupted (gethash buffer daedalus--interrupted-buffers)))
    (when had-unread
      (remhash buffer daedalus--unread-buffers))
    (when had-interrupted
      (remhash buffer daedalus--interrupted-buffers))
    (when (or had-unread had-interrupted)
      (daedalus--record-session buffer)
      t)))

(defun daedalus--mark-session-inactive (session-id &optional no-save)
  "Mark SESSION-ID inactive in `daedalus--session-store'.
Unless NO-SAVE is non-nil, persist the updated store to disk."
  (when session-id
    (daedalus--load-session-store)
    (when-let* ((existing (copy-alist (cdr (assoc session-id daedalus--session-store)))))
      (let ((changed nil))
        (dolist (key '("active" "active_order" "status"))
          (when (assoc key existing)
            (setq existing (assoc-delete-all key existing #'string=))
            (setq changed t)))
        (when changed
          (setf (alist-get session-id daedalus--session-store nil nil #'string=) existing)
          (unless no-save
            (daedalus--save-session-store)))))))

(defun daedalus--record-session (buffer &optional nickname-override no-save)
  "Record BUFFER's metadata and active state in `daedalus--session-store'.
When NICKNAME-OVERRIDE is non-nil, it may be a string to set the nickname
or the symbol `clear' to remove any saved nickname.
When NO-SAVE is non-nil, update in memory without writing to disk."
  (when-let* ((sid (daedalus--buffer-session-id buffer))
              (proj (daedalus--buffer-project-info buffer)))
    (daedalus--load-session-store)
    (with-current-buffer buffer
      (let* ((state (and (boundp 'agent-shell--state) agent-shell--state))
             (config (and state (map-elt state :agent-config)))
             (identifier (and config (map-elt config :identifier)))
             (agent-name (or (and config (map-elt config :buffer-name))
                             (and config (map-elt config :mode-line-name))))
             (raw-model (or (and state
                                 (fboundp 'agent-shell-get-model-name)
                                 (ignore-errors (agent-shell-get-model-name state)))
                            (and state (map-nested-elt state '(:session :model-id)))))
             (model (daedalus--format-model-name raw-model))
             (status-name (symbol-name (daedalus--buffer-status buffer)))
             (order (daedalus--ensure-creation-index buffer))
             (existing (copy-alist (or (cdr (assoc sid daedalus--session-store)) nil)))
             (now (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))
             (changed nil))
        (cl-flet ((put-field (key val)
                    (when (and val (not (equal (cdr (assoc key existing)) val)))
                      (setf (alist-get key existing nil nil #'string=) val)
                      (setq changed t))))
          (cond
           ((eq nickname-override 'clear)
            (when (assoc "nickname" existing)
              (setq existing (assoc-delete-all "nickname" existing #'string=))
              (setq changed t)))
           ((and (stringp nickname-override) (not (string-empty-p nickname-override)))
            (put-field "nickname" nickname-override)))
          (put-field "project_root" (car proj))
          (put-field "project_name" (cdr proj))
          (when identifier
            (put-field "agent" (if (symbolp identifier)
                                   (symbol-name identifier)
                                 identifier)))
          (put-field "agent_name" agent-name)
          (put-field "model" model)
          (put-field "active" t)
          (put-field "active_order" order)
          (put-field "status" status-name))
        (when (or changed (null (assoc sid daedalus--session-store)))
          (setf (alist-get "updated_at" existing nil nil #'string=) now)
          (setf (alist-get sid daedalus--session-store nil nil #'string=) existing)
          (unless no-save
            (daedalus--save-session-store)))))))

(defun daedalus--touch-session (buffer &optional inactive)
  "Update `updated_at' on BUFFER's persisted session record.
When INACTIVE is non-nil, also clear its active session markers."
  (when-let* ((sid (daedalus--buffer-session-id buffer)))
    (daedalus--record-session buffer nil t)
    (when-let* ((existing (copy-alist (cdr (assoc sid daedalus--session-store)))))
      (when inactive
        (dolist (key '("active" "active_order" "status"))
          (setq existing (assoc-delete-all key existing #'string=))))
      (setf (alist-get "updated_at" existing nil nil #'string=)
            (format-time-string "%Y-%m-%dT%H:%M:%SZ" nil t))
      (setf (alist-get sid daedalus--session-store nil nil #'string=) existing)
      (daedalus--save-session-store))))

(defun daedalus--on-kill-emacs ()
  "Snapshot all live Projectile-backed `agent-shell' sessions before exit."
  (setq daedalus--exiting t)
  (when (fboundp 'agent-shell-buffers)
    (let ((live-sids nil))
      (dolist (buf (agent-shell-buffers))
        (when (and (buffer-live-p buf)
                   (daedalus--buffer-project-info buf))
          (when-let* ((sid (daedalus--buffer-session-id buf)))
            (push sid live-sids)
            (daedalus--record-session buf nil t))))
      (when (and daedalus--session-store-loaded
                 (or live-sids daedalus--restored-once))
        ;; Only clear stale `active' entries if lazy restore already ran;
        ;; otherwise Emacs exited before opening Daedalus and previously
        ;; active sessions should remain preserved for the next launch.
        (when (or daedalus--restored-once (not daedalus-auto-restore))
          (dolist (pair daedalus--session-store)
            (let ((sid (car pair))
                  (rec (cdr pair)))
              (when (and (cdr (assoc "active" rec))
                         (not (member sid live-sids)))
                (daedalus--mark-session-inactive sid t)))))
        (daedalus--save-session-store)))))

(defun daedalus--persist-buffer-nickname (buffer nickname)
  "Persist NICKNAME (or clear it when nil) for BUFFER's ACP session."
  (if (and nickname (not (string-empty-p nickname)))
      (progn
        (puthash buffer nickname daedalus--buffer-nicknames)
        (daedalus--record-session buffer nickname))
    (remhash buffer daedalus--buffer-nicknames)
    (daedalus--record-session buffer 'clear)))

(defun daedalus--sync-buffer-nickname (buffer)
  "Sync nickname and metadata for BUFFER once its ACP session ID exists."
  (when-let* ((sid (daedalus--buffer-session-id buffer)))
    (let ((buf-nick (gethash buffer daedalus--buffer-nicknames))
          (stored-nick (let ((rec (daedalus--session-record sid)))
                         (cdr (assoc "nickname" rec)))))
      (cond
       ;; Buffer was nicknamed before its ACP session ID arrived: flush to disk.
       ((and buf-nick (not (equal buf-nick stored-nick)))
        (daedalus--record-session buffer buf-nick))
       ;; Resumed session already has a persisted nickname: apply to buffer too.
       ((and (null buf-nick) stored-nick (not (string-empty-p stored-nick)))
        (puthash buffer stored-nick daedalus--buffer-nicknames)
        (daedalus--apply-buffer-name buffer stored-nick)
        (daedalus--record-session buffer))
       (t
        (daedalus--record-session buffer))))))

(defun daedalus--delete-recent-session (session-id)
  "Remove SESSION-ID from `daedalus--session-store' and save."
  (daedalus--load-session-store)
  (setq daedalus--session-store
        (assoc-delete-all session-id daedalus--session-store #'string=))
  (daedalus--save-session-store))

(defun daedalus--collect-recent-entries (active-entries &optional unlimited)
  "Return inactive persisted session plists from `daedalus--session-store'.
ACTIVE-ENTRIES are the currently live agent entries to exclude.
Unless UNLIMITED is non-nil, cap the result at `daedalus-recent-limit'."
  (daedalus--load-session-store)
  (let ((active-sids (delq nil (mapcar (lambda (e) (plist-get e :session-id))
                                       active-entries)))
        (recent nil))
    (dolist (pair daedalus--session-store)
      (let* ((sid (car pair))
             (rec (cdr pair))
             (root (cdr (assoc "project_root" rec)))
             (proj-name (cdr (assoc "project_name" rec))))
        (when (and sid
                   (not (member sid active-sids))
                   root
                   (file-directory-p root))
          (let* ((nick (cdr (assoc "nickname" rec)))
                 (agent-name (or (cdr (assoc "agent_name" rec)) "Agent"))
                 (agent (cdr (assoc "agent" rec)))
                 (model (cdr (assoc "model" rec)))
                 (updated (or (cdr (assoc "updated_at" rec)) "")))
            (push (list :kind 'recent
                        :key sid
                        :session-id sid
                        :agent agent
                        :agent-name agent-name
                        :nickname nick
                        :display-name (or nick agent-name)
                        :model model
                        :project-root root
                        :project-name (or proj-name
                                          (file-name-nondirectory
                                           (directory-file-name root)))
                        :updated-at updated)
                  recent)))))
    (let ((sorted (cl-sort recent
                           (lambda (a b)
                             (string> (or (plist-get a :updated-at) "")
                                      (or (plist-get b :updated-at) ""))))))
      (if (and (not unlimited)
               (integerp daedalus-recent-limit)
               (> daedalus-recent-limit 0))
          (seq-take sorted daedalus-recent-limit)
        sorted))))

;;; Buffer & Entry Discovery

(defun daedalus--ensure-creation-index (buffer)
  "Return the stable creation sequence number for BUFFER, assigning one if new."
  (or (gethash buffer daedalus--creation-order)
      (puthash buffer (cl-incf daedalus--creation-seq) daedalus--creation-order)))

(defun daedalus--buffer-project-info (buffer)
  "Return (ROOT . NAME) for BUFFER if it belongs to a Projectile project, else nil."
  (when (and (buffer-live-p buffer)
             (fboundp 'projectile-project-root))
    (with-current-buffer buffer
      (let ((dir default-directory))
        (when (and dir (file-directory-p dir))
          (when-let* ((root (ignore-errors (projectile-project-root dir))))
            (cons (file-name-as-directory (expand-file-name root))
                  (or (ignore-errors (projectile-project-name root))
                      (file-name-nondirectory (directory-file-name root))))))))))

(defun daedalus--format-model-name (raw)
  "Return a clean display model name from RAW, stripping any provider prefix."
  (when (and (stringp raw) (not (string-empty-p raw)))
    (let* ((trimmed (string-trim raw))
           (short (if (string-match "/\\(.+\\)\\'" trimmed)
                      (match-string 1 trimmed)
                    trimmed)))
      (unless (string-empty-p short)
        short))))

(defun daedalus--buffer-entry (buffer)
  "Build a plist describing `agent-shell' BUFFER, or nil if not in a project."
  (when-let* ((proj (daedalus--buffer-project-info buffer)))
    (with-current-buffer buffer
      (let* ((state (and (boundp 'agent-shell--state) agent-shell--state))
             (config (and state (map-elt state :agent-config)))
             (agent-name (or (and config (map-elt config :buffer-name))
                             (and config (map-elt config :mode-line-name))
                             (buffer-name buffer)))
             (raw-model (or (and state
                                 (fboundp 'agent-shell-get-model-name)
                                 (ignore-errors (agent-shell-get-model-name state)))
                            (and state (map-nested-elt state '(:session :model-id)))))
             (model (daedalus--format-model-name raw-model))
             (status (daedalus--buffer-status buffer))
             (loading (if (fboundp 'agent-shell-initialized-p)
                          (not (ignore-errors
                                 (agent-shell-initialized-p :shell-buffer buffer)))
                        (null (and state (map-elt state :init-finished)))))
             (icon (when (and config
                              (bound-and-true-p agent-shell-show-config-icons)
                              (fboundp 'agent-shell--config-icon))
                     (ignore-errors (agent-shell--config-icon :config config)))))
        (daedalus--sync-buffer-nickname buffer)
        (let* ((nickname (daedalus--nickname-for-buffer buffer))
               (display-name (or nickname agent-name))
               (sid (daedalus--buffer-session-id buffer)))
          (list :kind 'active
                :key buffer
                :buffer buffer
                :session-id sid
                :agent-name agent-name
                :nickname nickname
                :display-name display-name
                :model model
                :status status
                :loading loading
                :project-root (car proj)
                :project-name (cdr proj)
                :icon icon
                :visible (and (get-buffer-window buffer nil) t)
                :created (daedalus--ensure-creation-index buffer)))))))

(defun daedalus--status-rank (status)
  "Return sort priority for STATUS (lower sorts first)."
  (pcase status
    ('blocked     0)
    ('interrupted 1)
    ('unread      2)
    ('busy        3)
    ('ready       4)
    (_            5)))

(defun daedalus--sort-entries (entries)
  "Return a sorted copy of ENTRIES according to `daedalus--sort-order'."
  (let ((copy (copy-sequence entries)))
    (cl-sort copy
             (pcase daedalus--sort-order
               ('status
                (lambda (a b)
                  (let ((ra (daedalus--status-rank (plist-get a :status)))
                        (rb (daedalus--status-rank (plist-get b :status))))
                    (if (/= ra rb)
                        (< ra rb)
                      (< (plist-get a :created) (plist-get b :created))))))
               ('project
                (lambda (a b)
                  (let ((pa (downcase (plist-get a :project-name)))
                        (pb (downcase (plist-get b :project-name))))
                    (if (not (string= pa pb))
                        (string< pa pb)
                      (< (plist-get a :created) (plist-get b :created))))))
               (_
                (lambda (a b)
                  (< (plist-get a :created) (plist-get b :created))))))))

(defun daedalus--collect-entries ()
  "Collect and sort entries for all Projectile-backed `agent-shell' buffers."
  (when (fboundp 'agent-shell-buffers)
    (let ((entries nil))
      (dolist (buf (agent-shell-buffers))
        (daedalus--ensure-subscribed buf)
        (when-let* ((entry (daedalus--buffer-entry buf)))
          (push entry entries)))
      (daedalus--sort-entries entries))))

;;; Event Subscriptions & Auto-Refresh

(defun daedalus--schedule-refresh (&rest _)
  "Schedule a debounced redraw of the Daedalus buffer if it exists."
  (when (get-buffer daedalus--buffer-name)
    (when (timerp daedalus--refresh-timer)
      (cancel-timer daedalus--refresh-timer))
    (setq daedalus--refresh-timer
          (run-at-time 0.05 nil #'daedalus--refresh-now))))

(defun daedalus--refresh-now ()
  "Immediately redraw the Daedalus buffer if it is live."
  (setq daedalus--refresh-timer nil)
  (when-let* ((buf (get-buffer daedalus--buffer-name)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (daedalus--render)))))

(defun daedalus--ensure-subscribed (shell-buffer)
  "Subscribe to lifecycle events on SHELL-BUFFER if not already subscribed."
  (when (and (buffer-live-p shell-buffer)
             (fboundp 'agent-shell-subscribe-to)
             (not (gethash shell-buffer daedalus--subscriptions)))
    (daedalus--ensure-creation-index shell-buffer)
    (let ((tokens
           (mapcar
            (lambda (ev)
              (agent-shell-subscribe-to
               :shell-buffer shell-buffer
               :event ev
               :on-event (lambda (_event)
                           (pcase ev
                             ('turn-complete
                              (remhash shell-buffer daedalus--interrupted-buffers)
                              (unless (eq (daedalus--shell-buffer-for
                                           (window-buffer (selected-window)))
                                          shell-buffer)
                                (puthash shell-buffer t daedalus--unread-buffers)))
                             ('input-submitted
                              (remhash shell-buffer daedalus--unread-buffers)
                              (remhash shell-buffer daedalus--interrupted-buffers))
                             ('init-finished
                              (remhash shell-buffer daedalus--auto-restore-buffers))
                             ('session-restored
                              (remhash shell-buffer daedalus--auto-restore-buffers)))
                           (daedalus--sync-buffer-nickname shell-buffer)
                           (daedalus--schedule-refresh))))
            daedalus--relevant-events)))
      (puthash shell-buffer tokens daedalus--subscriptions)
      (with-current-buffer shell-buffer
        (add-hook 'kill-buffer-hook #'daedalus--on-shell-killed nil t)))))

(defun daedalus--on-shell-killed ()
  "Record last-seen time, unsubscribe, and refresh when an `agent-shell' dies."
  (let ((buf (current-buffer)))
    (daedalus--touch-session buf (not daedalus--exiting))
    (when-let* ((tokens (gethash buf daedalus--subscriptions)))
      (when (fboundp 'agent-shell-unsubscribe)
        (dolist (tok tokens)
          (ignore-errors (agent-shell-unsubscribe :subscription tok))))
      (remhash buf daedalus--subscriptions))
    (remhash buf daedalus--creation-order)
    (remhash buf daedalus--buffer-nicknames)
    (remhash buf daedalus--unread-buffers)
    (remhash buf daedalus--interrupted-buffers)
    (remhash buf daedalus--auto-restore-buffers)
    ;; Defer slightly so `buffer-live-p' reflects the kill during refresh.
    (run-at-time 0.01 nil #'daedalus--schedule-refresh)))

(defun daedalus--shell-buffer-for (buffer)
  "Return the `agent-shell' buffer associated with BUFFER, or nil."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (cond
       ((derived-mode-p 'agent-shell-mode) buffer)
       ((and (or (derived-mode-p 'agent-shell-viewport-view-mode)
                 (derived-mode-p 'agent-shell-viewport-edit-mode))
             (fboundp 'agent-shell-viewport--shell-buffer))
        (agent-shell-viewport--shell-buffer buffer))))))

(defun daedalus--select-buffer-block (shell-buffer)
  "Move selection in `*Daedalus*' to the block for SHELL-BUFFER, if present."
  (when-let* (((buffer-live-p shell-buffer))
              (dbuf (get-buffer daedalus--buffer-name))
              ((buffer-live-p dbuf)))
    (with-current-buffer dbuf
      (let ((pos (daedalus--first-block-pos))
            (found nil))
        (while (and pos (not found))
          (if (eq (get-text-property pos 'daedalus-buffer) shell-buffer)
              (setq found pos)
            (let ((end (get-text-property pos 'daedalus-block-end)))
              (setq pos (and end
                             (< end (point-max))
                             (text-property-any end (point-max) 'daedalus-block t))))))
        (when found
          (goto-char found)
          (daedalus--sync-selection)
          (when-let* ((win (daedalus--get-window)))
            (set-window-point win (point))))))))

(defun daedalus--on-window-selection-change (frame)
  "Track the focused `agent-shell' buffer and sync `*Daedalus*' selection."
  (when (eq frame (selected-frame))
    (let* ((win (frame-selected-window frame))
           (buf (and (window-live-p win) (window-buffer win))))
      (cond
       ((when-let* ((shell-buf (daedalus--shell-buffer-for buf)))
          (setq daedalus--last-agent-buffer shell-buf)
          (when (daedalus--clear-attention-flags shell-buf)
            (daedalus--schedule-refresh))
          t))
       ((eq buf (get-buffer daedalus--buffer-name))
        (when (and (buffer-live-p daedalus--last-agent-buffer)
                   (not (mouse-event-p last-command-event)))
          (daedalus--select-buffer-block daedalus--last-agent-buffer)))
       (t
        (setq daedalus--last-agent-buffer nil))))))

(defun daedalus--on-window-change (&rest _)
  "Refresh Daedalus when visible windows change to update active-pane badges."
  (when (daedalus--get-window)
    (daedalus--schedule-refresh)))

(defun daedalus--on-agent-shell-mode ()
  "Hook run in `agent-shell-mode' to track new sessions in Daedalus."
  (daedalus--ensure-subscribed (current-buffer))
  (daedalus--schedule-refresh))

(defun daedalus--focus-main-window ()
  "Move window focus out of the Daedalus sidebar to a non-side main window.
Prevents `persp-mode' from recording the dedicated `*Daedalus*' side window
as the active window before switching workspaces (which otherwise causes
`+workspace/kill' to split a Doom dashboard window on return)."
  (when-let* ((sidebar (daedalus--get-window))
              ((eq (selected-window) sidebar))
              (main (seq-find
                     (lambda (w)
                       (and (not (eq w sidebar))
                            (not (window-parameter w 'window-side))
                            (not (window-dedicated-p w))))
                     (window-list (selected-frame) 'no-minibuf sidebar))))
    (select-window main)))

(defun daedalus--before-persp-deactivate (&rest _)
  "Ensure `*Daedalus*' is not the selected window when leaving a workspace."
  (daedalus--focus-main-window))

(defun daedalus--read-session-name (prompt &optional initial)
  "Read a trimmed session name with PROMPT and optional INITIAL input.
When `daedalus-require-session-name' is non-nil, reprompt until non-empty.
Returns a non-empty string, or nil if empty input is permitted."
  (if (not daedalus-require-session-name)
      (let ((input (string-trim (read-string prompt initial))))
        (unless (string-empty-p input) input))
    (let ((name nil)
          (current initial))
      (while (null name)
        (let ((input (string-trim (read-string prompt current))))
          (if (not (string-empty-p input))
              (setq name input)
            (setq current nil)
            (message "Session name cannot be empty")
            (sit-for 0.8))))
      name)))

(defun daedalus--interactive-call-p ()
  "Return non-nil when running inside an interactive Emacs command.
Returns nil during batch runs and `emacsclient -e' evaluations."
  (and (not noninteractive)
       (not (bound-and-true-p server-eval-args-left))
       this-command))

(defun daedalus--resolve-start-cwd (cwd)
  "Determine the effective working directory for an `agent-shell--start' call."
  (or cwd
      (ignore-errors
        (if (bound-and-true-p project-current-directory-override)
            (and (fboundp 'agent-shell--new-shell-cwd)
                 (agent-shell--new-shell-cwd))
          (and (fboundp 'agent-shell-cwd)
               (agent-shell-cwd))))
      default-directory))

(defun daedalus--directory-in-project-p (dir)
  "Return non-nil if DIR belongs to a Projectile project."
  (and dir
       (file-directory-p dir)
       (fboundp 'projectile-project-root)
       (ignore-errors (projectile-project-root dir))
       t))

(defun daedalus--around-agent-shell-start (orig-fn &rest args)
  "Enforce session naming for new Projectile-backed `agent-shell' sessions."
  (let* ((session-id (plist-get args :session-id))
         (cwd (daedalus--resolve-start-cwd (plist-get args :cwd)))
         (needs-name (and daedalus-require-session-name
                          (null session-id)
                          (daedalus--directory-in-project-p cwd)))
         (pending (and (stringp daedalus--pending-session-name)
                       (let ((s (string-trim daedalus--pending-session-name)))
                         (unless (string-empty-p s) s))))
         (name
          (cond
           ((not needs-name) pending)
           (pending pending)
           ((daedalus--interactive-call-p)
            (let* ((config (plist-get args :config))
                   (agent-name (or (and config (map-elt config :buffer-name)) "agent"))
                   (proj-name (or (ignore-errors (projectile-project-name cwd))
                                  (file-name-nondirectory
                                   (directory-file-name (expand-file-name cwd))))))
              (daedalus--read-session-name
               (format "Session name (%s @ %s): " agent-name proj-name))))
           (t
            (user-error
             "Daedalus: new sessions require a name; call (daedalus-start :name \"...\" :cwd %S :agent 'claude-code)"
             (expand-file-name cwd))))))
    (let ((shell-buffer (apply orig-fn args)))
      (when (and name (buffer-live-p shell-buffer))
        (puthash shell-buffer name daedalus--buffer-nicknames)
        (daedalus--apply-buffer-name shell-buffer name)
        (daedalus--ensure-subscribed shell-buffer)
        (daedalus--schedule-refresh))
      shell-buffer)))

(defun daedalus--around-agent-shell-restart (orig-fn &rest args)
  "Preserve the current session's Daedalus nickname across `agent-shell-restart'."
  (let* ((shell-buffer (and (fboundp 'agent-shell--current-shell)
                            (ignore-errors (agent-shell--current-shell))))
         (existing-nick (and shell-buffer
                             (daedalus--nickname-for-buffer shell-buffer)))
         (daedalus--pending-session-name
          (or daedalus--pending-session-name existing-nick)))
    (apply orig-fn args)))

(defun daedalus--around-resume-by-id (orig-fn &rest args)
  "Abort silently when a Daedalus auto-restored session fails to resume.
Prevents `agent-shell--initiate-session-resume-by-id' from falling back
to an interactive session picker or creating a blank session."
  (let ((shell-buffer (plist-get args :shell-buffer))
        (sid (plist-get args :session-id))
        (on-failure (plist-get args :on-failure)))
    (if (and (null on-failure)
             shell-buffer
             (gethash shell-buffer daedalus--auto-restore-buffers))
        (let ((label (or (daedalus--nickname-for-buffer shell-buffer) sid)))
          (apply orig-fn
                 (append
                  (list :on-failure
                        (lambda ()
                          (remhash shell-buffer daedalus--auto-restore-buffers)
                          (daedalus--mark-session-inactive sid)
                          (message "Daedalus: could not restore session %s; skipping" label)
                          (when (buffer-live-p shell-buffer)
                            (let ((kill-buffer-query-functions nil))
                              (kill-buffer shell-buffer)))))
                  args)))
      (apply orig-fn args))))

(defun daedalus--attach-hooks ()
  "Register hooks, advice, and subscribe to existing `agent-shell' buffers."
  (add-hook 'agent-shell-mode-hook #'daedalus--on-agent-shell-mode)
  (add-hook 'window-buffer-change-functions #'daedalus--on-window-change)
  (add-hook 'window-configuration-change-hook #'daedalus--on-window-change)
  (add-hook 'window-selection-change-functions #'daedalus--on-window-selection-change)
  (add-hook 'kill-emacs-hook #'daedalus--on-kill-emacs)
  (when (boundp 'persp-before-deactivate-functions)
    (add-hook 'persp-before-deactivate-functions #'daedalus--before-persp-deactivate))
  (when (fboundp 'agent-shell--start)
    (advice-add 'agent-shell--start :around #'daedalus--around-agent-shell-start))
  (when (fboundp 'agent-shell-restart)
    (advice-add 'agent-shell-restart :around #'daedalus--around-agent-shell-restart))
  (when (fboundp 'agent-shell--initiate-session-resume-by-id)
    (advice-add 'agent-shell--initiate-session-resume-by-id
                :around #'daedalus--around-resume-by-id))
  (when (fboundp 'agent-shell-buffers)
    (dolist (buf (agent-shell-buffers))
      (daedalus--ensure-subscribed buf))))

;;; Rendering Helpers

(defun daedalus--content-width ()
  "Return usable character width of the Daedalus window."
  (let ((win (get-buffer-window daedalus--buffer-name t)))
    (max 20 (1- (if (window-live-p win)
                    (window-body-width win)
                  daedalus-width)))))

(defun daedalus--status-meta (status)
  "Return (LABEL FACE) for STATUS."
  (pcase status
    ('blocked     (list "blocked"     'daedalus-status-blocked))
    ('interrupted (list "interrupted" 'daedalus-status-interrupted))
    ('unread      (list "unread"      'daedalus-status-unread))
    ('busy        (list "busy"        'daedalus-status-busy))
    (_            (list "ready"       'daedalus-status-ready))))

(defun daedalus--sort-label ()
  "Return a short human-readable label for `daedalus--sort-order'."
  (pcase daedalus--sort-order
    ('created "created")
    ('status  "status")
    ('project "project")
    (_ (symbol-name daedalus--sort-order))))

(defun daedalus--icon-project ()
  "Return a small repo/folder glyph."
  (if (fboundp 'nerd-icons-octicon)
      (nerd-icons-octicon "nf-oct-repo" :face 'daedalus-project)
    (propertize "▸" 'face 'daedalus-project)))

(defun daedalus--icon-agent ()
  "Return a small fallback agent glyph."
  (if (fboundp 'nerd-icons-codicon)
      (nerd-icons-codicon "nf-cod-hubot" :face 'daedalus-agent-name)
    (propertize "◈" 'face 'daedalus-agent-name)))

(defun daedalus--icon-sort ()
  "Return a small sort glyph."
  (if (fboundp 'nerd-icons-mdicon)
      (nerd-icons-mdicon "nf-md-sort" :face 'daedalus-header-button)
    "⇅"))

(defun daedalus--truncate (str max-width)
  "Truncate STR to MAX-WIDTH display columns with an ellipsis."
  (if (<= max-width 1)
      ""
    (truncate-string-to-width (or str "") max-width nil nil "…")))

(defun daedalus--entry-matches-filter-p (entry query)
  "Return non-nil if ENTRY matches space-separated case-insensitive QUERY."
  (if (or (null query) (string-empty-p (string-trim query)))
      t
    (let* ((tokens (split-string (downcase (string-trim query)) "[ \t]+" t))
           (status (plist-get entry :status))
           (haystack
            (downcase
             (mapconcat
              #'identity
              (delq nil
                    (list (plist-get entry :display-name)
                          (plist-get entry :nickname)
                          (plist-get entry :agent-name)
                          (plist-get entry :agent)
                          (plist-get entry :model)
                          (plist-get entry :project-name)
                          (and status (symbol-name status))))
              " "))))
      (cl-every (lambda (tok) (string-match-p (regexp-quote tok) haystack))
                tokens))))

(defun daedalus--filter-entries (entries query)
  "Return subset of ENTRIES matching QUERY."
  (if (or (null query) (string-empty-p (string-trim query)))
      entries
    (seq-filter (lambda (e) (daedalus--entry-matches-filter-p e query))
                entries)))

(defun daedalus--insert-header (count width &optional total-count)
  "Insert the Daedalus top bar for COUNT sessions within WIDTH columns.
When TOTAL-COUNT is non-nil and a filter is active, show COUNT/TOTAL-COUNT."
  (let* ((title (propertize "DAEDALUS" 'face 'daedalus-header))
         (badge (propertize
                 (if (and total-count daedalus--filter)
                     (format " (%d/%d)" count total-count)
                   (format " (%d)" count))
                 'face 'shadow))
         (sort-text (format "%s %s" (daedalus--icon-sort) (daedalus--sort-label)))
         (sort-btn (propertize
                    (concat "[" sort-text "]")
                    'face 'daedalus-header-button
                    'mouse-face 'highlight
                    'help-echo "Click or press `s' to cycle sort order"
                    'keymap (let ((km (make-sparse-keymap)))
                              (define-key km [mouse-1] #'daedalus-cycle-sort)
                              km)))
         (left (concat " " title badge))
         (gap (max 1 (- width (string-width left) (string-width sort-btn) 1))))
    (insert left (make-string gap ?\s) sort-btn "\n")
    (insert (propertize (make-string width ?─) 'face 'daedalus-separator) "\n")
    (when (and daedalus--filter (not (string-empty-p daedalus--filter)))
      (let* ((clear-km (let ((m (make-sparse-keymap)))
                         (define-key m [mouse-1] #'daedalus-clear-filter)
                         m))
             (edit-km (let ((m (make-sparse-keymap)))
                        (define-key m [mouse-1] #'daedalus-filter)
                        m))
             (clear-btn (propertize "[×]"
                                    'face 'daedalus-header-button
                                    'mouse-face 'highlight
                                    'help-echo "Click or press `ESC' to clear filter"
                                    'keymap clear-km))
             (prefix (propertize " / " 'face 'daedalus-header-button))
             (avail (max 4 (- width (string-width prefix) (string-width clear-btn) 2)))
             (query-str (propertize (daedalus--truncate daedalus--filter avail)
                                    'face 'daedalus-agent-name
                                    'mouse-face 'highlight
                                    'help-echo "Click or press `/' to edit filter"
                                    'keymap edit-km))
             (fgap (max 1 (- width (string-width prefix)
                             (string-width query-str) (string-width clear-btn) 1))))
        (insert prefix query-str (make-string fgap ?\s) clear-btn "\n")
        (insert (propertize (make-string width ?─) 'face 'daedalus-separator) "\n")))))

(defun daedalus--format-relative-time (iso-str)
  "Return a short relative time label (e.g. `5m', `2h', `3d') for ISO-STR."
  (when (and (stringp iso-str) (not (string-empty-p iso-str)))
    (condition-case nil
        (let ((secs (max 0 (floor (float-time
                                   (time-subtract (current-time)
                                                  (date-to-time iso-str)))))))
          (cond ((< secs 60) "now")
                ((< secs 3600) (format "%dm" (/ secs 60)))
                ((< secs 86400) (format "%dh" (/ secs 3600)))
                ((< secs (* 30 86400)) (format "%dd" (/ secs 86400)))
                (t (format "%dmo" (/ secs (* 30 86400))))))
      (error nil))))

(defun daedalus--insert-block (entry width index)
  "Insert a single styled card block for active ENTRY of WIDTH and INDEX."
  (pcase-let* ((buf (plist-get entry :buffer))
               (display-name (plist-get entry :display-name))
               (model (plist-get entry :model))
               (status (plist-get entry :status))
               (loading (plist-get entry :loading))
               (project-name (plist-get entry :project-name))
               (visible (plist-get entry :visible))
               (icon (or (plist-get entry :icon) (daedalus--icon-agent)))
               (`(,status-label ,status-face) (daedalus--status-meta status))
               (bar (propertize (if visible "┃" "│") 'face status-face))
               (dot (propertize "●" 'face status-face))
               (status-str (propertize status-label 'face status-face))
               (inner-width (max 10 (- width 4)))
               (start (point)))
    ;; Top breathing line inside card
    (insert " " bar "\n")
    ;; Line 1: Agent icon + nickname (or agent name)
    (let* ((prefix (concat " " bar " " icon " "))
           (avail (max 6 (- width (string-width prefix) 1))))
      (insert prefix
              (propertize (daedalus--truncate display-name avail)
                          'face 'daedalus-agent-name)
              "\n"))
    ;; Subtitle: active model, or grey "loading..." while initializing
    (cond
     (model
      (insert " " bar "   "
              (propertize (daedalus--truncate model (max 6 (- inner-width 2)))
                          'face 'daedalus-model)
              "\n"))
     (loading
      (insert " " bar "   "
              (propertize "loading..." 'face 'daedalus-loading)
              "\n")))
    ;; Status line: colored dot + status label
    (insert " " bar " " dot " " status-str "\n")
    ;; Project line: icon + Projectile project name
    (let* ((proj-prefix (concat " " bar " " (daedalus--icon-project) " "))
           (avail (max 6 (- width (string-width proj-prefix) 1))))
      (insert proj-prefix
              (propertize (daedalus--truncate project-name avail)
                          'face 'daedalus-project)
              "\n"))
    ;; Bottom breathing line inside card
    (insert " " bar "\n")
    (let ((end (point)))
      (add-text-properties
       start end
       (list 'daedalus-block t
             'daedalus-block-index index
             'daedalus-block-start start
             'daedalus-block-end end
             'daedalus-key buf
             'daedalus-buffer buf
             'daedalus-entry entry
             'help-echo "RET/Click: open agent | o: open workspace | r: rename | d: kill"))
      ;; Keep `mouse-face' inside an overlay (not a text property) so Emacs
      ;; highlights the full rectangular card cleanly without bleeding onto
      ;; neighboring separator lines.
      (let ((ov (make-overlay start end)))
        (overlay-put ov 'mouse-face 'daedalus-selected-block)
        (overlay-put ov 'daedalus-hover-overlay t)
        (overlay-put ov 'evaporate t)))
    ;; Subtle divider between cards
    (insert (propertize (concat " " (make-string (max 1 (- width 2)) ?─))
                        'face 'daedalus-separator)
            "\n")))

(defun daedalus--insert-recent-header (count width &optional expanded)
  "Insert the collapsible Recent section header for COUNT items in WIDTH cols.
When EXPANDED is non-nil, show the expanded arrow regardless of
`daedalus--recent-collapsed'."
  (let* ((arrow (if (and daedalus--recent-collapsed (not expanded)) "▸" "▾"))
         (label (format " %s RECENT (%d)" arrow count))
         (km (let ((m (make-sparse-keymap)))
               (define-key m [mouse-1] #'daedalus-toggle-recent)
               m)))
    (insert "\n")
    (insert (propertize label
                        'face 'daedalus-section-header
                        'mouse-face 'highlight
                        'help-echo "Click or press `TAB' to toggle Recent sessions"
                        'keymap km)
            "\n")
    (insert (propertize (concat " " (make-string (max 1 (- width 2)) ?─))
                        'face 'daedalus-separator)
            "\n")))

(defun daedalus--insert-recent-block (entry width index)
  "Insert a compact card block for inactive recent ENTRY of WIDTH and INDEX."
  (let* ((sid (plist-get entry :session-id))
         (display-name (plist-get entry :display-name))
         (model (plist-get entry :model))
         (project-name (plist-get entry :project-name))
         (ago (daedalus--format-relative-time (plist-get entry :updated-at)))
         (bar (propertize "┆" 'face 'daedalus-separator))
         (start (point)))
    ;; Line 1: Dimmed resume icon + name + relative time
    (let* ((prefix (concat " " bar " ↺ "))
           (ago-str (when ago (propertize ago 'face 'daedalus-recent-meta)))
           (ago-w (if ago-str (1+ (string-width ago-str)) 0))
           (avail (max 6 (- width (string-width prefix) ago-w 1)))
           (name-str (propertize (daedalus--truncate display-name avail)
                                 'face 'daedalus-recent-name))
           (pad (when ago-str
                  (make-string
                   (max 1 (- width (string-width prefix)
                             (string-width name-str) (string-width ago-str) 1))
                   ?\s))))
      (insert prefix name-str (or pad "") (or ago-str "") "\n"))
    ;; Optional subtitle: model
    (when model
      (insert " " bar "   "
              (propertize (daedalus--truncate model (max 6 (- width 6)))
                          'face 'daedalus-recent-meta)
              "\n"))
    ;; Project line
    (let* ((proj-prefix (concat " " bar " " (daedalus--icon-project) " "))
           (avail (max 6 (- width (string-width proj-prefix) 1))))
      (insert proj-prefix
              (propertize (daedalus--truncate project-name avail)
                          'face 'daedalus-recent-meta)
              "\n"))
    (let ((end (point)))
      (add-text-properties
       start end
       (list 'daedalus-block t
             'daedalus-block-index index
             'daedalus-block-start start
             'daedalus-block-end end
             'daedalus-key sid
             'daedalus-entry entry
             'help-echo "RET/Click: resume session | o: open workspace | r: rename | d: forget"))
      ;; Keep `mouse-face' inside an overlay (not a text property) so Emacs
      ;; highlights the full rectangular card cleanly without bleeding onto
      ;; neighboring separator lines.
      (let ((ov (make-overlay start end)))
        (overlay-put ov 'mouse-face 'daedalus-selected-block)
        (overlay-put ov 'daedalus-hover-overlay t)
        (overlay-put ov 'evaporate t)))
    (insert (propertize (concat " " (make-string (max 1 (- width 2)) ?─))
                        'face 'daedalus-separator)
            "\n")))

(defun daedalus--insert-empty (width &optional filtering)
  "Insert the empty state message formatted for WIDTH.
When FILTERING is non-nil, show a filter-specific empty message."
  (insert "\n")
  (if filtering
      (progn
        (insert "  " (propertize "No matching sessions" 'face 'daedalus-empty) "\n\n")
        (insert "  "
                (propertize "Press " 'face 'shadow)
                (propertize "ESC" 'face 'daedalus-header-button)
                (propertize " to clear filter." 'face 'shadow)
                "\n"))
    (insert "  " (propertize "No active agents" 'face 'daedalus-empty) "\n\n")
    (insert "  "
            (propertize "Press " 'face 'shadow)
            (propertize "n" 'face 'daedalus-header-button)
            (propertize " to start a new session" 'face 'shadow)
            "\n")
    (insert "  "
            (propertize "in a Projectile project." 'face 'shadow)
            "\n"))
  (ignore width))

(defun daedalus--render ()
  "Render the Daedalus sidebar contents in the current buffer."
  (let* ((inhibit-read-only t)
         (filtering (and daedalus--filter (not (string-empty-p daedalus--filter))))
         (all-entries (daedalus--collect-entries))
         (all-recent (daedalus--collect-recent-entries all-entries t))
         (entries (daedalus--filter-entries all-entries daedalus--filter))
         (matching-recent (daedalus--filter-entries all-recent daedalus--filter))
         (recent-total (length matching-recent))
         (recent (if (and (integerp daedalus-recent-limit)
                          (> daedalus-recent-limit 0))
                     (seq-take matching-recent daedalus-recent-limit)
                   matching-recent))
         (width (daedalus--content-width))
         (prev-key (or (get-text-property (point) 'daedalus-key)
                       daedalus--selected-key))
         (win (get-buffer-window (current-buffer) t))
         (win-start (and win (window-start win)))
         (idx 0)
         (target-pos nil))
    (erase-buffer)
    (daedalus--insert-header (length entries) width (length all-entries))
    (if (null entries)
        (unless (and filtering recent)
          (daedalus--insert-empty width filtering))
      (dolist (entry entries)
        (let ((block-start (point)))
          (daedalus--insert-block entry width idx)
          (when (and (null target-pos)
                     prev-key
                     (equal (plist-get entry :key) prev-key))
            (setq target-pos block-start)))
        (setq idx (1+ idx))))
    (when recent
      (daedalus--insert-recent-header recent-total width filtering)
      (when (or filtering (not daedalus--recent-collapsed))
        (dolist (entry recent)
          (let ((block-start (point)))
            (daedalus--insert-recent-block entry width idx)
            (when (and (null target-pos)
                       prev-key
                       (equal (plist-get entry :key) prev-key))
              (setq target-pos block-start)))
          (setq idx (1+ idx)))))
    (if-let* ((dest (or target-pos (daedalus--first-block-pos))))
        (progn
          (goto-char dest)
          (daedalus--sync-selection))
      (setq daedalus--selected-key nil)
      (daedalus--clear-highlight)
      (goto-char (point-min)))
    (when (and win (window-live-p win))
      (when win-start
        (set-window-start win (min win-start (point-max)) t))
      (set-window-point win (point)))
    (set-buffer-modified-p nil)))

;;; Block Navigation & Highlighting

(defun daedalus--block-bounds-at (&optional pos)
  "Return (START . END) for the block at POS (defaults to point), or nil."
  (let ((p (or pos (point))))
    (when (and (< p (point-max))
               (get-text-property p 'daedalus-block))
      (cons (get-text-property p 'daedalus-block-start)
            (get-text-property p 'daedalus-block-end)))))

(defun daedalus--first-block-pos ()
  "Return the start position of the first block, or nil."
  (text-property-any (point-min) (point-max) 'daedalus-block t))

(defun daedalus--last-block-pos ()
  "Return the start position of the last block, or nil."
  (let ((pos (daedalus--first-block-pos))
        (last nil))
    (while pos
      (setq last pos)
      (let ((end (get-text-property pos 'daedalus-block-end)))
        (setq pos (and end
                       (< end (point-max))
                       (text-property-any end (point-max) 'daedalus-block t)))))
    last))

(defun daedalus--clear-highlight ()
  "Remove the active block highlight overlay."
  (when (overlayp daedalus--block-overlay)
    (delete-overlay daedalus--block-overlay)
    (setq daedalus--block-overlay nil)))

(defun daedalus--sync-selection ()
  "Snap point to the current block and update the whole-block overlay."
  (let ((bounds (or (daedalus--block-bounds-at (point))
                    (when-let* ((first (daedalus--first-block-pos)))
                      (daedalus--block-bounds-at first)))))
    (if (null bounds)
        (daedalus--clear-highlight)
      (let* ((start (car bounds))
             (end (cdr bounds))
             (entry (get-text-property start 'daedalus-entry)))
        (goto-char start)
        (when (eq (plist-get entry :kind) 'active)
          (forward-line 1))
        (setq daedalus--selected-key (get-text-property start 'daedalus-key))
        (unless (overlayp daedalus--block-overlay)
          (setq daedalus--block-overlay (make-overlay start end))
          (overlay-put daedalus--block-overlay 'face 'daedalus-selected-block)
          (overlay-put daedalus--block-overlay 'priority 50))
        (move-overlay daedalus--block-overlay start end)))))

(defun daedalus--post-command-sync ()
  "Keep selection and overlay valid after arbitrary navigation commands."
  (when (derived-mode-p 'daedalus-mode)
    (unless (daedalus--block-bounds-at (point))
      (when-let* ((nearest (or (text-property-any (point) (point-max) 'daedalus-block t)
                               (daedalus--last-block-pos))))
        (goto-char nearest)))
    (when-let* ((bounds (daedalus--block-bounds-at (point))))
      (let ((start (car bounds))
            (end (cdr bounds)))
        (setq daedalus--selected-key (get-text-property start 'daedalus-key))
        (unless (overlayp daedalus--block-overlay)
          (setq daedalus--block-overlay (make-overlay start end))
          (overlay-put daedalus--block-overlay 'face 'daedalus-selected-block)
          (overlay-put daedalus--block-overlay 'priority 50))
        (move-overlay daedalus--block-overlay start end)))))

(defun daedalus--next-block-pos (&optional pos)
  "Return the start position of the block immediately after POS, or nil."
  (let* ((bounds (daedalus--block-bounds-at (or pos (point))))
         (search-from (if bounds (cdr bounds) (or pos (point)))))
    (and (< search-from (point-max))
         (text-property-any search-from (point-max) 'daedalus-block t))))

(defun daedalus-next-block (&optional count)
  "Move forward COUNT blocks (default 1)."
  (interactive "p")
  (let ((n (or count 1)))
    (if (< n 0)
        (daedalus-previous-block (- n))
      (dotimes (_ n)
        (when-let* ((next (daedalus--next-block-pos (point))))
          (goto-char next)))
      (daedalus--sync-selection))))

(defun daedalus--previous-block-pos (&optional pos)
  "Return the start position of the block immediately before POS, or nil."
  (let* ((bounds (daedalus--block-bounds-at (or pos (point))))
         (cur-start (if bounds (car bounds) (or pos (point))))
         (prev-pos nil)
         (scan (daedalus--first-block-pos)))
    (while (and scan (< scan cur-start))
      (setq prev-pos scan)
      (let ((end (get-text-property scan 'daedalus-block-end)))
        (setq scan (and end
                        (< end cur-start)
                        (text-property-any end cur-start 'daedalus-block t)))))
    prev-pos))

(defun daedalus-previous-block (&optional count)
  "Move backward COUNT blocks (default 1)."
  (interactive "p")
  (let ((n (or count 1)))
    (if (< n 0)
        (daedalus-next-block (- n))
      (dotimes (_ n)
        (when-let* ((prev-pos (daedalus--previous-block-pos (point))))
          (goto-char prev-pos)))
      (daedalus--sync-selection))))

(defun daedalus-first-block ()
  "Jump to the first block."
  (interactive)
  (when-let* ((pos (daedalus--first-block-pos)))
    (goto-char pos)
    (daedalus--sync-selection)))

(defun daedalus-last-block ()
  "Jump to the last block."
  (interactive)
  (when-let* ((pos (daedalus--last-block-pos)))
    (goto-char pos)
    (daedalus--sync-selection)))

;;; Actions

(defun daedalus--entry-at-point ()
  "Return the entry plist for the block at point, or signal a `user-error'."
  (or (get-text-property (point) 'daedalus-entry)
      (user-error "No agent block at point")))

(defun daedalus--pick-main-window (target-buffer)
  "Select a main-pane window for TARGET-BUFFER, matching Treemacs's default logic.
If TARGET-BUFFER is already displayed in a window on the current frame, reuse
that window.  Otherwise use the next non-side window (splitting if none exists)."
  (or (get-buffer-window target-buffer nil)
      (let* ((sidebar (get-buffer-window daedalus--buffer-name nil))
             (candidates
              (seq-filter
               (lambda (w)
                 (and (not (window-parameter w 'window-side))
                      (not (window-dedicated-p w))))
               (window-list (selected-frame) 'no-minibuf sidebar))))
        (or (car candidates)
            ;; Fall back to any non-sidebar window if all remaining are dedicated.
            (seq-find (lambda (w) (not (eq w sidebar)))
                      (window-list (selected-frame) 'no-minibuf sidebar))
            (split-window-right)))))

(defun daedalus--resolve-agent-config (agent-id &optional no-prompt)
  "Return the resolved `agent-shell' config matching AGENT-ID.
AGENT-ID may be a config alist (with `:identifier'), a symbol, or a string.
Unless NO-PROMPT is non-nil, prompt interactively if no match is found."
  (require 'agent-shell)
  (if (and (listp agent-id) (map-elt agent-id :identifier))
      agent-id
    (let* ((sym (and agent-id
                     (if (symbolp agent-id) agent-id (intern agent-id))))
           (configs (when (fboundp 'agent-shell--resolved-agent-configs)
                      (agent-shell--resolved-agent-configs)))
           (matched (and sym
                         (seq-find (lambda (c) (eq (map-elt c :identifier) sym))
                                   configs))))
      (or matched
          (if no-prompt
              (user-error "Unknown agent config: %S (available: %S)"
                          agent-id
                          (mapcar (lambda (c) (map-elt c :identifier)) configs))
            (agent-shell-select-config :prompt "Resume with agent: "))
          (user-error "No agent config selected")))))

(defun daedalus--show-new-shell (shell-buffer &optional from-sidebar)
  "Display SHELL-BUFFER according to where the command was invoked.
From the sidebar (FROM-SIDEBAR), use the main pane.  From an `agent-shell'
buffer, replace it in the selected window.  Otherwise use `agent-shell''s
display action."
  (cond
   (from-sidebar
    (select-window (daedalus--pick-main-window shell-buffer))
    (switch-to-buffer shell-buffer))
   ((daedalus--shell-buffer-for (current-buffer))
    (switch-to-buffer shell-buffer))
   ((and (bound-and-true-p agent-shell-prefer-viewport-interaction)
         (fboundp 'agent-shell-viewport--show-buffer))
    (agent-shell-viewport--show-buffer :shell-buffer shell-buffer))
   (t (agent-shell--display-buffer shell-buffer))))

(defun daedalus--resume-recent-entry (entry &optional from-sidebar)
  "Resume the inactive recent session described by ENTRY.
When FROM-SIDEBAR is non-nil (or called from `daedalus-mode'), display the
resumed buffer in the main pane; otherwise use `agent-shell''s display action."
  (let* ((sid (plist-get entry :session-id))
         (root (plist-get entry :project-root))
         (nick (plist-get entry :nickname))
         (config (daedalus--resolve-agent-config (plist-get entry :agent)))
         (in-sidebar (or from-sidebar (derived-mode-p 'daedalus-mode))))
    (unless (and root (file-directory-p root))
      (user-error "Project directory no longer exists: %s" root))
    (daedalus--attach-hooks)
    (let* ((default-directory (expand-file-name root))
           (shell-buffer
            (agent-shell--start
             :config config
             :cwd default-directory
             :session-id sid
             :new-session t
             :no-focus t)))
      (when (and nick (not (string-empty-p nick)))
        (puthash shell-buffer nick daedalus--buffer-nicknames)
        (daedalus--apply-buffer-name shell-buffer nick))
      (setq daedalus--last-agent-buffer shell-buffer)
      (daedalus--ensure-subscribed shell-buffer)
      (daedalus--refresh-now)
      (daedalus--select-buffer-block shell-buffer)
      (daedalus--show-new-shell shell-buffer in-sidebar)
      shell-buffer)))

(defun daedalus-open-agent ()
  "Open the selected active agent, or resume the selected recent session."
  (interactive)
  (let ((entry (daedalus--entry-at-point)))
    (if (eq (plist-get entry :kind) 'recent)
        (daedalus--resume-recent-entry entry)
      (let ((buf (plist-get entry :buffer)))
        (unless (buffer-live-p buf)
          (daedalus-refresh)
          (user-error "That agent-shell buffer is no longer alive"))
        (when (daedalus--clear-attention-flags buf)
          (daedalus--schedule-refresh))
        (let ((win (daedalus--pick-main-window buf)))
          (select-window win)
          (switch-to-buffer buf))))))

(defun daedalus--find-project-workspace (project-root project-name)
  "Return the existing Doom workspace name for PROJECT-ROOT/PROJECT-NAME, or nil."
  (when (and (bound-and-true-p persp-mode)
             (fboundp '+workspace-list-names)
             (fboundp '+workspace-get))
    (let ((true-root (file-truename project-root)))
      (or (seq-find
           (lambda (name)
             (when-let* ((ws (+workspace-get name t))
                         (ws-root (persp-parameter '+workspace-project ws)))
               (ignore-errors (file-equal-p ws-root true-root))))
           (+workspace-list-names))
          (and (+workspace-get project-name t) project-name)))))

(defun daedalus-open-workspace ()
  "Switch to the Doom workspace for the selected block's Projectile project.
If no workspace exists for that project, create it and open Magit."
  (interactive)
  (let* ((entry (daedalus--entry-at-point))
         (root (plist-get entry :project-root))
         (name (plist-get entry :project-name)))
    (unless (file-directory-p root)
      (user-error "Project directory does not exist: %s" root))
    (if (and (bound-and-true-p persp-mode)
             (fboundp '+workspace-switch))
        (progn
          (daedalus--focus-main-window)
          (if-let* ((existing (daedalus--find-project-workspace root name)))
              (+workspace-switch existing)
            (let* ((true-root (file-truename root))
                   (ws (+workspace-new name)))
              (set-persp-parameter '+workspace-project true-root ws)
              (+workspace-switch name)
              (when (fboundp 'doom-fallback-buffer)
                (with-current-buffer (doom-fallback-buffer)
                  (setq-local default-directory true-root)))
              (if (fboundp 'magit-status-setup-buffer)
                  (let ((default-directory true-root))
                    (magit-status-setup-buffer true-root))
                (dired true-root)))))
      ;; Fallback when persp-mode / Doom workspaces are not active.
      (if (fboundp 'magit-status-setup-buffer)
          (magit-status-setup-buffer root)
        (dired root)))))

(defun daedalus-rename-session ()
  "Set a persisted nickname for the selected block's session.
When `daedalus-require-session-name' is nil, submitting an empty string
reverts to the default agent name."
  (interactive)
  (let* ((entry (daedalus--entry-at-point))
         (current (or (plist-get entry :nickname) ""))
         (agent (plist-get entry :agent-name))
         (prompt (if daedalus-require-session-name
                     (format "Name for %s: " agent)
                   (format "Nickname for %s (empty to clear): " agent))))
    (if (eq (plist-get entry :kind) 'recent)
        (let* ((sid (plist-get entry :session-id))
               (nick (daedalus--read-session-name prompt current)))
          (daedalus--load-session-store)
          (when-let* ((rec (copy-alist (cdr (assoc sid daedalus--session-store)))))
            (if nick
                (setf (alist-get "nickname" rec nil nil #'string=) nick)
              (setq rec (assoc-delete-all "nickname" rec #'string=)))
            (setf (alist-get sid daedalus--session-store nil nil #'string=) rec)
            (daedalus--save-session-store))
          (daedalus--refresh-now)
          (if nick
              (message "Renamed recent session to %s" nick)
            (message "Cleared session nickname")))
      (let ((buf (plist-get entry :buffer)))
        (unless (buffer-live-p buf)
          (daedalus-refresh)
          (user-error "That agent-shell buffer is no longer alive"))
        (let ((nick (daedalus--read-session-name prompt current)))
          (daedalus--persist-buffer-nickname buf nick)
          (daedalus--apply-buffer-name buf nick)
          (daedalus--refresh-now)
          (if nick
              (message "Renamed session to %s" nick)
            (message "Cleared session nickname")))))))

(defun daedalus-kill-agent ()
  "Kill the selected active agent, or forget the selected recent session."
  (interactive)
  (let* ((entry (daedalus--entry-at-point))
         (label (plist-get entry :display-name))
         (project (plist-get entry :project-name))
         (prev-pos (daedalus--previous-block-pos (point)))
         (prev-key (and prev-pos (get-text-property prev-pos 'daedalus-key)))
         (prev-buf (and prev-pos (get-text-property prev-pos 'daedalus-buffer)))
         (next-pos (daedalus--next-block-pos (point)))
         (next-buf (and next-pos (get-text-property next-pos 'daedalus-buffer))))
    (if (eq (plist-get entry :kind) 'recent)
        (when (y-or-n-p (format "Remove %s (%s) from Recent? " label project))
          (setq daedalus--selected-key prev-key)
          (when prev-pos
            (goto-char prev-pos)
            (daedalus--sync-selection))
          (daedalus--delete-recent-session (plist-get entry :session-id))
          (daedalus--refresh-now))
      (let ((buf (plist-get entry :buffer)))
        (unless (buffer-live-p buf)
          (daedalus-refresh)
          (user-error "That agent-shell buffer is no longer alive"))
        (let ((win (get-buffer-window buf nil))
              (replacement (or (and (buffer-live-p prev-buf) prev-buf)
                               (and (buffer-live-p next-buf) next-buf))))
          (setq daedalus--selected-key (or prev-key replacement))
          (when prev-pos
            (goto-char prev-pos)
            (daedalus--sync-selection))
          (if-let* ((any-win (or win (get-buffer-window buf t))))
              (with-selected-window any-win
                (kill-current-buffer))
            (kill-buffer buf))
          (when (and win (window-live-p win) (buffer-live-p replacement))
            (set-window-buffer win replacement))
          ;; Prevent window-selection sync from overriding our target block.
          (setq daedalus--last-agent-buffer nil)
          (daedalus--refresh-now))))))

(defun daedalus-interrupt-agent ()
  "Interrupt the selected active `agent-shell' session."
  (interactive)
  (let ((entry (daedalus--entry-at-point)))
    (when (eq (plist-get entry :kind) 'recent)
      (user-error "Cannot interrupt an inactive session"))
    (let ((buf (plist-get entry :buffer))
          (status (plist-get entry :status))
          (label (plist-get entry :display-name)))
      (unless (buffer-live-p buf)
        (daedalus-refresh)
        (user-error "That agent-shell buffer is no longer alive"))
      (unless (memq status '(busy blocked))
        (user-error "%s is not currently running" label))
      (with-current-buffer buf
        (agent-shell-interrupt t))
      (daedalus--schedule-refresh)
      (message "Interrupted %s" label))))

(defun daedalus-toggle-unread ()
  "Toggle the unread flag on the selected active agent session."
  (interactive)
  (let ((entry (daedalus--entry-at-point)))
    (when (eq (plist-get entry :kind) 'recent)
      (user-error "Only active sessions can be marked unread"))
    (let ((buf (plist-get entry :buffer)))
      (unless (buffer-live-p buf)
        (daedalus-refresh)
        (user-error "That agent-shell buffer is no longer alive"))
      (if (gethash buf daedalus--unread-buffers)
          (remhash buf daedalus--unread-buffers)
        (puthash buf t daedalus--unread-buffers))
      (daedalus--record-session buf)
      (daedalus--refresh-now))))

(defun daedalus-toggle-recent ()
  "Toggle visibility of the Recent sessions section."
  (interactive)
  (setq daedalus--recent-collapsed (not daedalus--recent-collapsed))
  (daedalus--refresh-now))

(defun daedalus-cycle-sort ()
  "Cycle through `daedalus-sort-modes' and redraw the sidebar."
  (interactive)
  (let* ((modes (or daedalus-sort-modes '(created status project)))
         (rest (cdr (memq daedalus--sort-order modes))))
    (setq daedalus--sort-order (or (car rest) (car modes))))
  (daedalus--refresh-now)
  (message "Daedalus sort: %s" (daedalus--sort-label)))

(defun daedalus-filter ()
  "Interactively filter active and inactive sessions in the Daedalus sidebar.
Updates the sidebar live as you type.  Submit an empty string to clear,
or press `C-g' to cancel and restore the previous filter."
  (interactive)
  (let* ((orig daedalus--filter)
         (accepted nil)
         (on-change
          (lambda (&rest _)
            (let* ((raw (minibuffer-contents-no-properties))
                   (trimmed (string-trim raw)))
              (setq daedalus--filter (unless (string-empty-p trimmed) trimmed))
              (daedalus--refresh-now)))))
    (unwind-protect
        (let ((result
               (minibuffer-with-setup-hook
                   (lambda ()
                     (add-hook 'after-change-functions on-change nil t))
                 (read-string "Filter sessions: " orig))))
          (let ((trimmed (string-trim result)))
            (setq daedalus--filter (unless (string-empty-p trimmed) trimmed)
                  accepted t)))
      (unless accepted
        (setq daedalus--filter orig))
      (daedalus--refresh-now))))

(defun daedalus-clear-filter ()
  "Clear the active Daedalus sidebar filter, if any."
  (interactive)
  (when daedalus--filter
    (setq daedalus--filter nil)
    (daedalus--refresh-now)))

(defun daedalus-refresh ()
  "Manually refresh the Daedalus sidebar."
  (interactive)
  (daedalus--attach-hooks)
  (daedalus--refresh-now))

;;; Major Mode

(defvar daedalus-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'daedalus-open-agent)
    (define-key map (kbd "<return>") #'daedalus-open-agent)
    (define-key map (kbd "o") #'daedalus-open-workspace)
    (define-key map (kbd "r") #'daedalus-rename-session)
    (define-key map (kbd "R") #'daedalus/restore)
    (define-key map (kbd "u") #'daedalus-toggle-unread)
    (define-key map (kbd "x") #'daedalus-interrupt-agent)
    (define-key map (kbd "d") #'daedalus-kill-agent)
    (define-key map (kbd "n") #'daedalus/new)
    (define-key map (kbd "s") #'daedalus-cycle-sort)
    (define-key map (kbd "/") #'daedalus-filter)
    (define-key map (kbd "<escape>") #'daedalus-clear-filter)
    (define-key map (kbd "TAB") #'daedalus-toggle-recent)
    (define-key map (kbd "<tab>") #'daedalus-toggle-recent)
    (define-key map (kbd "g r") #'daedalus-refresh)
    (define-key map (kbd "C-n") #'daedalus-next-block)
    (define-key map (kbd "C-p") #'daedalus-previous-block)
    (define-key map (kbd "<down>") #'daedalus-next-block)
    (define-key map (kbd "<up>") #'daedalus-previous-block)
    (define-key map (kbd "M-<") #'daedalus-first-block)
    (define-key map (kbd "M->") #'daedalus-last-block)
    (define-key map [mouse-1] #'daedalus--mouse-click)
    (define-key map [double-mouse-1] #'daedalus--mouse-click)
    (define-key map [down-mouse-3] #'daedalus--mouse-menu)
    (define-key map [mouse-3] #'ignore)
    map)
  "Keymap for `daedalus-mode'.")

(defun daedalus--mouse-click (event)
  "Handle a mouse click EVENT on a Daedalus block by selecting and opening it."
  (interactive "e")
  (mouse-set-point event)
  (when (daedalus--block-bounds-at (point))
    (daedalus--sync-selection)
    (daedalus-open-agent)))

(defun daedalus--mouse-menu (event)
  "Pop up a context menu for the block right-clicked by EVENT."
  (interactive "e")
  (mouse-set-point event)
  (when (daedalus--block-bounds-at (point))
    (daedalus--sync-selection)
    (let* ((entry (daedalus--entry-at-point))
           (recent-p (eq (plist-get entry :kind) 'recent))
           (project (plist-get entry :project-name))
           (menu (make-sparse-keymap (plist-get entry :display-name))))
      (define-key menu [kill-buffer]
        `(menu-item ,(if recent-p "Forget Recent Session" "Kill Agent Buffer")
                    daedalus-kill-agent))
      (when (and (not recent-p)
                 (memq (plist-get entry :status) '(busy blocked)))
        (define-key menu [interrupt-agent]
          '(menu-item "Interrupt Agent" daedalus-interrupt-agent)))
      (unless recent-p
        (let ((unread-p (gethash (plist-get entry :buffer) daedalus--unread-buffers)))
          (define-key menu [toggle-unread]
            `(menu-item ,(if unread-p "Mark as Read" "Mark as Unread")
                        daedalus-toggle-unread))))
      (define-key menu [rename-session]
        '(menu-item "Rename Session" daedalus-rename-session))
      (define-key menu [open-workspace]
        `(menu-item ,(format "Open Workspace (%s)" project)
                    daedalus-open-workspace))
      (define-key menu [open-buffer]
        `(menu-item ,(if recent-p "Resume Session" "Open Agent Buffer")
                    daedalus-open-agent))
      (when-let* ((choice (x-popup-menu event menu))
                  (cmd (lookup-key menu (apply #'vector choice))))
        (when (commandp cmd)
          (call-interactively cmd))))))

(define-derived-mode daedalus-mode special-mode "Daedalus"
  "Major mode for the Daedalus `agent-shell' sidebar."
  :group 'daedalus
  (setq-local truncate-lines t
              cursor-type nil
              cursor-in-non-selected-windows nil
              mode-line-format nil
              buffer-read-only t
              window-size-fixed 'width
              global-hl-line-mode nil)
  (when (boundp 'evil-motion-state-cursor)
    (setq-local evil-motion-state-cursor '(nil)
                evil-normal-state-cursor '(nil)
                evil-default-cursor '(nil)))
  (when (bound-and-true-p hl-line-mode)
    (hl-line-mode -1))
  (when (bound-and-true-p display-line-numbers-mode)
    (display-line-numbers-mode -1))
  (when (bound-and-true-p vi-tilde-fringe-mode)
    (vi-tilde-fringe-mode -1))
  (add-hook 'post-command-hook #'daedalus--post-command-sync nil t))

;;; Window Management & Public Commands

(defun daedalus--get-window ()
  "Return the Daedalus sidebar window in the current frame/workspace, or nil."
  (get-buffer-window daedalus--buffer-name nil))

(defun daedalus--get-or-create-buffer ()
  "Return the Daedalus buffer, creating and initializing it if needed."
  (let ((buf (get-buffer-create daedalus--buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'daedalus-mode)
        (daedalus-mode)))
    buf))

(defun daedalus--restore-saved-entry (sid rec)
  "Resume persisted active session SID with record REC in the background.
Returns the created `agent-shell' buffer, or nil if skipped."
  (let* ((root (cdr (assoc "project_root" rec)))
         (nick (cdr (assoc "nickname" rec)))
         (agent (cdr (assoc "agent" rec)))
         (saved-status (cdr (assoc "status" rec)))
         (label (or nick (cdr (assoc "agent_name" rec)) sid)))
    (cond
     ((not (and root (file-directory-p root)))
      (daedalus--mark-session-inactive sid)
      (message "Daedalus: skipping %s (project directory missing: %s)" label root)
      nil)
     (t
      (condition-case err
          (let* ((config (daedalus--resolve-agent-config agent t))
                 (default-directory (expand-file-name root))
                 (shell-buffer
                  (let ((agent-shell-mode-hook
                         (cons (lambda ()
                                 (puthash (current-buffer) t
                                          daedalus--auto-restore-buffers))
                               agent-shell-mode-hook)))
                    (agent-shell--start
                     :config config
                     :cwd default-directory
                     :session-id sid
                     :new-session t
                     :no-focus t))))
            (when (buffer-live-p shell-buffer)
              (puthash shell-buffer t daedalus--auto-restore-buffers)
              (when (and nick (not (string-empty-p nick)))
                (puthash shell-buffer nick daedalus--buffer-nicknames)
                (daedalus--apply-buffer-name shell-buffer nick))
              (pcase saved-status
                ("unread"
                 (puthash shell-buffer t daedalus--unread-buffers))
                ((or "busy" "blocked" "interrupted")
                 (puthash shell-buffer t daedalus--interrupted-buffers)))
              (daedalus--ensure-subscribed shell-buffer)
              (daedalus--record-session shell-buffer)
              shell-buffer))
        (error
         (daedalus--mark-session-inactive sid)
         (message "Daedalus: could not restore %s: %s"
                  label (error-message-string err))
         nil))))))

(defun daedalus--maybe-restore-active-sessions ()
  "Lazily restore previously active sessions once per Emacs session."
  (when (and daedalus-auto-restore (not daedalus--restored-once))
    (setq daedalus--restored-once t)
    (daedalus--load-session-store)
    (let* ((live-sids (when (fboundp 'agent-shell-buffers)
                        (delq nil (mapcar #'daedalus--buffer-session-id
                                          (agent-shell-buffers)))))
           (to-restore nil))
      (dolist (pair daedalus--session-store)
        (let ((sid (car pair))
              (rec (cdr pair)))
          (when (and sid
                     (cdr (assoc "active" rec))
                     (not (member sid live-sids)))
            (push pair to-restore))))
      (when to-restore
        (require 'agent-shell)
        (daedalus--attach-hooks)
        (setq to-restore
              (cl-sort to-restore
                       (lambda (a b)
                         (let ((oa (cdr (assoc "active_order" (cdr a))))
                               (ob (cdr (assoc "active_order" (cdr b)))))
                           (cond
                            ((and (numberp oa) (numberp ob) (/= oa ob)) (< oa ob))
                            ((numberp oa) t)
                            ((numberp ob) nil)
                            (t (string< (or (cdr (assoc "updated_at" (cdr a))) "")
                                        (or (cdr (assoc "updated_at" (cdr b))) ""))))))))
        (dolist (pair to-restore)
          (daedalus--restore-saved-entry (car pair) (cdr pair)))))))

;;;###autoload
(defun daedalus/open ()
  "Open the Daedalus sidebar in the current workspace and focus it."
  (interactive)
  (daedalus--attach-hooks)
  (daedalus--maybe-restore-active-sessions)
  (when-let* ((cur-shell (daedalus--shell-buffer-for (current-buffer))))
    (setq daedalus--last-agent-buffer cur-shell))
  (let* ((buf (daedalus--get-or-create-buffer))
         (win (or (daedalus--get-window)
                  (display-buffer-in-side-window
                   buf
                   `((side . left)
                     (slot . ,daedalus-window-slot)
                     (window-width . ,daedalus-width)
                     (preserve-size . (t . nil))
                     (window-parameters
                      . ((no-delete-other-windows . t))))))))
    (set-window-dedicated-p win t)
    (with-current-buffer buf
      (daedalus--render))
    (when (buffer-live-p daedalus--last-agent-buffer)
      (daedalus--select-buffer-block daedalus--last-agent-buffer))
    (select-window win)
    (set-window-point win (with-current-buffer buf (point)))
    win))

;;;###autoload
(defun daedalus/close ()
  "Close the Daedalus sidebar in the current workspace."
  (interactive)
  (when-let* ((win (daedalus--get-window)))
    (delete-window win)))

;;;###autoload
(defun daedalus/toggle ()
  "Toggle the Daedalus sidebar in the current workspace."
  (interactive)
  (if (daedalus--get-window)
      (daedalus/close)
    (daedalus/open)))

;;;###autoload
(cl-defun daedalus-start (&key name cwd agent config display from-sidebar)
  "Programmatically start a named `agent-shell' session tracked by Daedalus.

NAME must be a non-empty string when `daedalus-require-session-name' is non-nil.
CWD is the working directory (defaults to `default-directory').
AGENT is an agent identifier symbol/string (e.g. `claude-code', `pi'), or pass
a resolved CONFIG alist directly.
When DISPLAY is non-nil, display the new buffer (respecting FROM-SIDEBAR).
Returns the created `agent-shell' buffer."
  (require 'agent-shell)
  (let* ((trimmed (and (stringp name) (string-trim name)))
         (valid-name (and trimmed (not (string-empty-p trimmed)) trimmed)))
    (when (and daedalus-require-session-name (null valid-name))
      (user-error "Daedalus: :name must be a non-empty string"))
    (let* ((dir (file-name-as-directory (expand-file-name (or cwd default-directory))))
           (_ (unless (file-directory-p dir)
                (user-error "Directory does not exist: %s" dir)))
           (resolved-config
            (cond
             (config config)
             (agent (daedalus--resolve-agent-config agent t))
             (t (user-error "Daedalus: :agent or :config is required")))))
      (daedalus--attach-hooks)
      (let* ((default-directory dir)
             (daedalus--pending-session-name valid-name)
             (shell-buffer
              (agent-shell--start
               :config resolved-config
               :cwd dir
               :session-strategy 'new
               :new-session t
               :no-focus t)))
        (when valid-name
          (puthash shell-buffer valid-name daedalus--buffer-nicknames)
          (daedalus--apply-buffer-name shell-buffer valid-name))
        (setq daedalus--last-agent-buffer shell-buffer)
        (daedalus--ensure-subscribed shell-buffer)
        (daedalus--refresh-now)
        (daedalus--select-buffer-block shell-buffer)
        (when display
          (daedalus--show-new-shell shell-buffer from-sidebar))
        shell-buffer))))

;;;###autoload
(defun daedalus/new ()
  "Start a new `agent-shell' session for a Projectile project, agent, and name."
  (interactive)
  (require 'projectile)
  (require 'agent-shell)
  (let* ((projects (projectile-relevant-known-projects))
         (_ (unless projects
              (user-error "No known Projectile projects")))
         (project (projectile-completing-read "Project for new agent: " projects))
         (dir (expand-file-name project))
         (proj-name (projectile-project-name dir))
         (config (or (agent-shell-select-config
                      :prompt (format "Start agent in %s: " proj-name))
                     (user-error "No agent config selected")))
         (agent-name (or (map-elt config :buffer-name) "agent"))
         (name (when daedalus-require-session-name
                 (daedalus--read-session-name
                  (format "Session name (%s @ %s): " agent-name proj-name)))))
    (daedalus-start :name name
                    :cwd dir
                    :config config
                    :display t
                    :from-sidebar (derived-mode-p 'daedalus-mode))))

;;;###autoload
(defun daedalus/restore ()
  "Pick any inactive saved session from history and resume it."
  (interactive)
  (require 'agent-shell)
  (let* ((active (daedalus--collect-entries))
         (history (daedalus--collect-recent-entries active t)))
    (unless history
      (user-error "No inactive sessions in Daedalus history"))
    (let* ((name-w (apply #'max
                          (mapcar (lambda (e)
                                    (string-width (plist-get e :display-name)))
                                  history)))
           (proj-w (apply #'max
                          (mapcar (lambda (e)
                                    (string-width (plist-get e :project-name)))
                                  history)))
           (candidates
            (mapcar
             (lambda (e)
               (let* ((name (propertize (plist-get e :display-name)
                                        'face 'daedalus-agent-name))
                      (proj (propertize (plist-get e :project-name)
                                        'face 'daedalus-project))
                      (model (or (plist-get e :model) ""))
                      (model-str (if (string-empty-p model)
                                     ""
                                   (concat "  " (propertize model 'face 'daedalus-model))))
                      (ago (or (daedalus--format-relative-time (plist-get e :updated-at)) ""))
                      (ago-str (if (string-empty-p ago)
                                   ""
                                 (concat "  " (propertize ago 'face 'daedalus-recent-meta))))
                      (label (concat
                              (string-pad name (+ name-w 2))
                              (string-pad proj (+ proj-w 2))
                              model-str
                              ago-str)))
                 (cons label e)))
             history))
           (selection
            (completing-read
             "Restore session: "
             (lambda (string pred action)
               (if (eq action 'metadata)
                   '(metadata
                     (display-sort-function . identity)
                     (cycle-sort-function . identity))
                 (complete-with-action action candidates string pred)))
             nil t))
           (entry (cdr (assoc selection candidates))))
      (when entry
        (daedalus--resume-recent-entry entry (derived-mode-p 'daedalus-mode))))))

;;; Global Navigation & Rename

(defun daedalus--cycle-agent (step)
  "Switch to the active agent STEP positions away from the current one.
Order follows the sidebar sort.  Starts from the current agent buffer, else
the last selected one."
  (let* ((bufs (delq nil (mapcar (lambda (e) (plist-get e :buffer))
                                 (daedalus--collect-entries))))
         (cur (or (daedalus--shell-buffer-for (current-buffer))
                  daedalus--last-agent-buffer))
         (idx (and cur (seq-position bufs cur #'eq))))
    (unless bufs (user-error "No active agent sessions"))
    (let* ((n (length bufs))
           (target (nth (if idx
                            (mod (+ idx step) n)
                          (if (> step 0) 0 (1- n)))
                        bufs)))
      (when (daedalus--clear-attention-flags target)
        (daedalus--schedule-refresh))
      (setq daedalus--last-agent-buffer target)
      (select-window (daedalus--pick-main-window target))
      (switch-to-buffer target)
      (daedalus--select-buffer-block target))))

;;;###autoload
(defun daedalus/next-agent ()
  "Switch to the next active agent session."
  (interactive)
  (daedalus--cycle-agent 1))

;;;###autoload
(defun daedalus/previous-agent ()
  "Switch to the previous active agent session."
  (interactive)
  (daedalus--cycle-agent -1))

;;;###autoload
(defun daedalus/rename ()
  "Rename the current agent session, or the block at point in the sidebar."
  (interactive)
  (if (derived-mode-p 'daedalus-mode)
      (daedalus-rename-session)
    (let* ((buf (or (daedalus--shell-buffer-for (current-buffer))
                    (user-error "Not in an agent-shell buffer")))
           (current (or (daedalus--nickname-for-buffer buf) ""))
           (prompt (if daedalus-require-session-name
                       "Session name: "
                     "Nickname (empty to clear): "))
           (nick (daedalus--read-session-name prompt current)))
      (daedalus--persist-buffer-nickname buf nick)
      (daedalus--apply-buffer-name buf nick)
      (daedalus--refresh-now)
      (message (if nick "Renamed session to %s" "Cleared session nickname") nick))))

(provide 'daedalus)
;;; daedalus.el ends here
