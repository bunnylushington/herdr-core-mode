;;; herdr-core.el --- Native Emacs client and workspace manager for herdr-core (hc) -*- lexical-binding: t; -*-

;; Author: Bunny Lushington
;; Version: 1.0.0
;; Package-Requires: ((emacs "29.1") (transient "0.4.0") (seq "2.24"))
;; Keywords: tools, terminals, agents
;; URL: https://github.com/bunnylushington/herdr-core-mode

;;; Commentary:
;; Native Emacs integration for `herdr-core' (`hc').
;; Unlike `herdr.el' (which embeds the full `herdr' TUI multiplexer inside a
;; single terminal buffer), `herdr-core.el' uses Emacs itself as the window
;; and tab manager:
;; - Each `hc' terminal (`t1', `t2', ...) attaches in its own native `ghostel'
;;   buffer (`*hc:<project>:<id>*') via `hc attach <id>'.
;; - A dedicated Emacs side-window (`*herdr-core-sidebar*') displays all
;;   projects, live terminals, OSC 7501 statuses, and Antigravity conversation
;;   titles/artifact badges.
;; - A persistent background `hc events --json' stream updates the sidebar,
;;   in-memory terminal cache, and tab-bar indicator in real time without
;;   polling timers.
;; - Automatic session persistence (`~/.config/herdr-core/emacs-sessions.json')
;;   allows resurrecting `agy --resume <uuid>' terminals after a reboot via
;;   `herdr-core-resurrect'.

;;; Code:

(require 'seq)
(require 'transient)
(require 'json)
(require 'cl-lib)
(require 'subr-x)

(declare-function ghostel-exec "ghostel")
(declare-function ghostel--send-event "ghostel")
(declare-function ghostel-send-key "ghostel")
(declare-function ghostel-send-string "ghostel")
(declare-function herdr-core-agy-import-recent-output "herdr-core-agy")
(declare-function herdr-core-agy-import-recent-output-to-buffer "herdr-core-agy")
(declare-function herdr-core-agy-browse-focused-terminal "herdr-core-agy")
(declare-function herdr-core-agy-browse "herdr-core-agy")
(declare-function herdr-core-agy-browse-all "herdr-core-agy")
(declare-function herdr-core-agy-browse-rules "herdr-core-agy")
(declare-function herdr-core-agy-artifacts-panel "herdr-core-agy")
(declare-function herdr-core-agy-search-artifacts "herdr-core-agy")
(declare-function project-root "project")
(declare-function posframe-show "posframe")
(declare-function posframe-delete "posframe")
(declare-function posframe-workable-p "posframe")
(declare-function posframe-poshandler-frame-center "posframe")

(defgroup herdr-core nil
  "Native Emacs client for herdr-core (`hc')."
  :prefix "herdr-core-"
  :group 'tools)

(defface herdr-core-sidebar-terminal-face
  '((t :inherit default))
  "Face for idle, unfocused terminal titles in `*herdr-core-sidebar*'."
  :group 'herdr-core)

(defface herdr-core-sidebar-active-terminal-face
  '((t :inherit bold))
  "Face for the currently focused terminal title in `*herdr-core-sidebar*'."
  :group 'herdr-core)

(defface herdr-core-sidebar-working-terminal-face
  '((t :inherit warning :weight semi-bold))
  "Face for actively working terminal titles in `*herdr-core-sidebar*'."
  :group 'herdr-core)

(defface herdr-core-sidebar-inactive-terminal-face
  '((t :inherit shadow))
  "Face for inactive shell terminal titles in `*herdr-core-sidebar*'."
  :group 'herdr-core)

(defcustom herdr-core-executable
  (or (executable-find "hc")
      (let ((local-hc (expand-file-name "~/.local/bin/hc")))
        (and (file-executable-p local-hc) local-hc))
      "hc")
  "Path to the `hc' (`herdr-core') executable."
  :type 'string
  :group 'herdr-core)

(defcustom herdr-core-honoria-executable nil
  "Path or name of the `honoria' CLI executable.
When nil, `herdr-core-honoria-available-p' searches `exec-path' and
`herdr-core-honoria-extra-path' for `honoria'.  Set to \"\" to disable
Honoria integration explicitly."
  :type '(choice (const :tag "Auto-detect" nil) string)
  :group 'herdr-core)

(defcustom herdr-core-honoria-extra-path
  '("~/.local/bin" "/opt/homebrew/bin" "/usr/local/bin")
  "Additional directories searched for `honoria' and prepended to `PATH'."
  :type '(repeat directory)
  :group 'herdr-core)

(defun herdr-core-honoria-resolve-executable ()
  "Return resolved path to the `honoria' CLI executable, or nil if unavailable."
  (let ((exe (if (null herdr-core-honoria-executable)
                 "honoria"
               herdr-core-honoria-executable)))
    (when (and (stringp exe) (not (string-empty-p exe)))
      (if (file-name-directory exe)
          (let ((expanded (expand-file-name exe)))
            (and (file-executable-p expanded) expanded))
        (or (executable-find exe)
            (seq-find #'file-executable-p
                      (mapcar (lambda (d) (expand-file-name exe d))
                              herdr-core-honoria-extra-path)))))))

(defun herdr-core-honoria-available-p ()
  "Return non-nil when the `honoria' CLI executable is available."
  (and (herdr-core-honoria-resolve-executable) t))

(defcustom herdr-core-active-backend 'agy
  "The active agent backend for `herdr-core-mode'."
  :type 'symbol
  :group 'herdr-core)

(defcustom herdr-core-use-separate-frame t
  "If non-nil, display the Herdr Core Command Center in a separate OS frame.
The frame is named \"Herdr Core Command Center\"."
  :type 'boolean
  :group 'herdr-core)

(defcustom herdr-core-sidebar-width 28
  "Width in columns of the `*herdr-core-sidebar*' side window."
  :type 'integer
  :group 'herdr-core)

(defcustom herdr-core-sidebar-min-width 24
  "Minimum width in columns of the `*herdr-core-sidebar*' side window."
  :type 'integer
  :group 'herdr-core)

(defcustom herdr-core-sidebar-fit-on-focus t
  "If non-nil, resize `*herdr-core-sidebar*' to fit its longest line on focus."
  :type 'boolean
  :group 'herdr-core)

(defcustom herdr-core-sidebar-max-width 80
  "Maximum width in columns when auto-fitting `*herdr-core-sidebar*'.
When nil, only clamped to half the frame width."
  :type '(choice (const :tag "No fixed limit" nil)
                 integer)
  :group 'herdr-core)

(defcustom herdr-core-sidebar-auto-focus-on-nav t
  "If non-nil, moving up/down in `*herdr-core-sidebar*' displays that session."
  :type 'boolean
  :group 'herdr-core)

(defcustom herdr-core-sidebar-show-branch t
  "If non-nil, display each terminal's Git branch in `*herdr-core-sidebar*'."
  :type 'boolean
  :group 'herdr-core)

(defcustom herdr-core-auto-align-on-tab-select nil
  "If non-nil, automatically align/focus project terminals when selecting tabs."
  :type 'boolean
  :group 'herdr-core)

(defcustom herdr-core-prompt-draft-file
  (expand-file-name "herdr-core-prompt-draft.md" user-emacs-directory)
  "File path where active `*herdr-core-prompt*' drafts are auto-saved."
  :type 'file
  :group 'herdr-core)

(defcustom herdr-core-sessions-file
  (expand-file-name "~/.config/herdr-core/emacs-sessions.json")
  "File path where live agent terminals and conversation IDs are persisted."
  :type 'file
  :group 'herdr-core)

(defcustom herdr-core-resurrect-excluded-apps
  '("honoria-polish" "honoria-deps")
  "Terminal `app' labels excluded from session persistence and resurrection."
  :type '(repeat string)
  :group 'herdr-core)

(defvar herdr-core-backends nil
  "Alist of registered backends for `herdr-core-mode'.")

(defvar herdr-core-prompt-history nil
  "History of prompts sent to `herdr-core' terminals.")

(defvar herdr-core--terminals-cache nil
  "Cached list of terminal alists from `hc ls --json' / `hc events --json'.")

(defvar herdr-core--terminal-details-cache (make-hash-table :test #'equal)
  "Cache mapping terminal address -> `(TIMESTAMP . FULL-ALIST)' from `hc get'.")

(defvar herdr-core--terminal-details-inflight (make-hash-table :test #'equal)
  "Set of terminal addresses currently being fetched asynchronously via `hc get'.")

(defvar herdr-core--detail-cache-ttl 30.0
  "Seconds before a cached `hc get --json' entry is refreshed in the background.")

(defvar herdr-core--events-refresh-inflight nil
  "Non-nil while an asynchronous `hc ls --json' refresh is running.")

(defvar herdr-core--events-refresh-pending nil
  "Non-nil when another event arrived while an async refresh was in flight.")

(defvar herdr-core--sidebar-rerender-timer nil
  "Short debounce timer for non-blocking sidebar re-renders after async updates.")

(defvar herdr-core--focused-terminal-id nil
  "Address (e.g. \"t1\") of the most recently focused `herdr-core' terminal in Emacs.")

(defvar herdr-core--events-process nil
  "Background process running `hc events --json' for push updates.")

(defvar herdr-core--events-partial ""
  "Partial line buffer for `herdr-core--events-process'.")

(defvar herdr-core--events-refresh-timer nil
  "Debounce timer for coalescing bursts of `hc events --json' updates.")

(defvar herdr-core--events-reconnect-timer nil
  "Timer for restarting `hc events --json' if the stream exits unexpectedly.")

(defvar herdr-core--last-persisted-sessions nil
  "Last session list persisted to `herdr-core-sessions-file'.")

(defvar herdr-core--enforcing-sidebar-width nil
  "Non-nil while `herdr-core--enforce-sidebar-width' is resizing.")

(defvar-local herdr-core--buffer-terminal-id nil
  "The `hc' terminal address (e.g. \"t1\") attached in this `ghostel' buffer.")
(put 'herdr-core--buffer-terminal-id 'permanent-local t)

(defvar-local herdr-core--buffer-project nil
  "The project label associated with this `hc' terminal buffer.")
(put 'herdr-core--buffer-project 'permanent-local t)

;; --- Backend Interface Specification ---

(cl-defstruct herdr-core-backend
  "Structure defining a pluggable `herdr-core' agent backend."
  name              ; Symbol identifying the backend (e.g. 'agy)
  get-sessions      ; Function returning list of (DisplayName SessionID Workspace)
  get-artifacts     ; Function (session-id) returning list of artifact filenames
  get-cwd           ; Function returning current focused terminal cwd
  import-output     ; Function pruning raw terminal output string
  extract-output    ; Function (terminal-id &optional raw-p lines) returning clean last response
  get-session-title ; Function (terminal-alist) returning active session title string with badge
  get-session-id    ; Function (terminal-alist) returning active conversation UUID string
  agent-name)       ; String command/identifier for the agent (e.g. "agy")

;;;###autoload
(defun herdr-core-register-backend (backend)
  "Register a pluggable agent BACKEND for `herdr-core-mode'."
  (setq herdr-core-backends
        (assq-delete-all (herdr-core-backend-name backend) herdr-core-backends))
  (push (cons (herdr-core-backend-name backend) backend) herdr-core-backends))

(defun herdr-core--get-backend ()
  "Get the active `herdr-core-backend' structure."
  (cdr (assq herdr-core-active-backend herdr-core-backends)))

;; --- Project Root Helpers ---

(defun herdr-core--project-root (&optional dir)
  "Get the root directory of DIR or the current project if in one."
  (or (and (null dir)
           (fboundp 'otpp-get-tab-root-dir)
           (otpp-get-tab-root-dir))
      (when (and (fboundp 'project-current)
                 (fboundp 'project-root))
        (let ((proj (project-current nil dir)))
          (when proj
            (expand-file-name (project-root proj)))))
      (and dir (expand-file-name dir))))

(defun herdr-core--project-name (&optional dir)
  "Get the project name for DIR or the current project root."
  (let ((root (herdr-core--project-root dir)))
    (when root
      (file-name-nondirectory (directory-file-name root)))))

(defun herdr-core--sanitize-name (str)
  "Sanitize STR into a valid `hc' terminal name (1-32 chars of [a-z0-9-_])."
  (let* ((down (downcase (or str "agent")))
         (clean (replace-regexp-in-string "[^a-z0-9-_]+" "-" down))
         (trimmed (replace-regexp-in-string "\\`-+\\|-+\\'" "" clean)))
    (if (string-empty-p trimmed)
        "agent"
      (substring trimmed 0 (min 32 (length trimmed))))))

;; --- JSON-RPC 2.0 & CLI Transport ---

(defun herdr-core--parse-json (json-str)
  "Parse JSON-STR into an alist with list arrays, or nil on error."
  (when (and (stringp json-str) (not (string-empty-p (string-trim json-str))))
    (ignore-errors
      (if (fboundp 'json-parse-string)
          (json-parse-string json-str
                             :object-type 'alist
                             :array-type 'list
                             :null-object nil
                             :false-object nil)
        (let ((json-object-type 'alist)
              (json-array-type 'list)
              (json-null nil)
              (json-false nil))
          (json-read-from-string json-str))))))

(defun herdr-core-rpc-request-string (id method &optional params)
  "Build a line-delimited JSON-RPC 2.0 request string for ID, METHOD, and PARAMS."
  (concat (json-serialize
           `((jsonrpc . "2.0")
             (id . ,(or id 1))
             (method . ,method)
             (params . ,(or params (make-hash-table :test 'equal)))))
          "\n"))

(defun herdr-core-rpc-call (method &optional params)
  "Invoke JSON-RPC 2.0 METHOD with PARAMS over `hc connect' and return `result'."
  (let ((req (herdr-core-rpc-request-string 1 method params)))
    (with-temp-buffer
      (let ((exit-code (call-process-region
                        req nil herdr-core-executable
                        nil t nil "connect" "--json")))
        (when (zerop exit-code)
          (goto-char (point-min))
          (let* ((line (buffer-substring-no-properties
                        (line-beginning-position) (line-end-position)))
                 (resp (herdr-core--parse-json line)))
            (cdr (assoc 'result resp))))))))

(defun herdr-core--run-cli (args-list)
  "Run `herdr-core-executable' with ARGS-LIST and return parsed JSON."
  (with-temp-buffer
    (let ((exit-code (apply #'call-process herdr-core-executable nil t nil args-list)))
      (when (zerop exit-code)
        (herdr-core--parse-json (buffer-string))))))

(defun herdr-core--run-cli-async (args-list callback)
  "Run `herdr-core-executable' with ARGS-LIST asynchronously.
Calls CALLBACK with the parsed JSON result (or nil on failure)."
  (let ((out-buf (generate-new-buffer " *hc-cli-async*")))
    (condition-case nil
        (make-process
         :name (format "hc-%s" (or (car args-list) "cli"))
         :buffer out-buf
         :command (cons herdr-core-executable args-list)
         :noquery t
         :sentinel
         (lambda (proc _event)
           (when (memq (process-status proc) '(exit signal))
             (let* ((ok (and (eq (process-status proc) 'exit)
                             (zerop (process-exit-status proc))))
                    (raw (when (and ok (buffer-live-p out-buf))
                           (with-current-buffer out-buf (buffer-string)))))
               (when (buffer-live-p out-buf)
                 (kill-buffer out-buf))
               (funcall callback (and raw (herdr-core--parse-json raw)))))))
      (error
       (when (buffer-live-p out-buf)
         (kill-buffer out-buf))
       (funcall callback nil)))))

;; --- Terminal Discovery & Label Helpers ---

(defun herdr-core--prune-terminal-details (live-terms)
  "Remove cached detail entries for terminals not present in LIVE-TERMS."
  (let ((live-set (make-hash-table :test #'equal)))
    (dolist (it live-terms)
      (when-let* ((addr (cdr (assoc 'address it))))
        (puthash addr t live-set)))
    (let ((stale nil))
      (maphash (lambda (k _v)
                 (unless (gethash k live-set)
                   (push k stale)))
               herdr-core--terminal-details-cache)
      (dolist (k stale)
        (remhash k herdr-core--terminal-details-cache)))))

(defun herdr-core-terminal-list (&optional include-finished)
  "Return list of terminal alists from `herdr-core'.
Unless INCLUDE-FINISHED is non-nil, only returns live terminals."
  (let* ((args (if include-finished
                   '("ls" "--json" "--all")
                 '("ls" "--json")))
         (data (herdr-core--run-cli args))
         (terms (cdr (assoc 'terminals data)))
         (live (if include-finished
                   (seq-filter (lambda (it) (string= (cdr (assoc 'state it)) "live")) terms)
                 terms)))
    (setq herdr-core--terminals-cache live)
    (herdr-core--prune-terminal-details live)
    terms))

(defun herdr-core-terminal-list-async (callback &optional include-finished)
  "Fetch live terminals from `herdr-core' asynchronously and pass them to CALLBACK."
  (let ((args (if include-finished
                  '("ls" "--json" "--all")
                '("ls" "--json"))))
    (herdr-core--run-cli-async
     args
     (lambda (data)
       (if (null data)
           (funcall callback nil)
         (let* ((terms (cdr (assoc 'terminals data)))
                (live (if include-finished
                          (seq-filter (lambda (it) (string= (cdr (assoc 'state it)) "live")) terms)
                        terms)))
           (setq herdr-core--terminals-cache live)
           (herdr-core--prune-terminal-details live)
           (funcall callback terms)))))))

(defun herdr-core-terminal-get (terminal-id)
  "Return the full terminal record alist for TERMINAL-ID via `hc get --json'."
  (let ((res (herdr-core--run-cli (list "get" "--json" terminal-id))))
    (when (and res (stringp terminal-id))
      (puthash terminal-id (cons (float-time) res) herdr-core--terminal-details-cache))
    res))

(defun herdr-core--schedule-sidebar-rerender ()
  "Schedule a cheap, non-blocking sidebar re-render from cached state."
  (when (and (get-buffer "*herdr-core-sidebar*")
             (not (timerp herdr-core--sidebar-rerender-timer)))
    (setq herdr-core--sidebar-rerender-timer
          (run-at-time 0.05 nil
                       (lambda ()
                         (setq herdr-core--sidebar-rerender-timer nil)
                         (when (and herdr-core--terminals-cache
                                    (get-buffer "*herdr-core-sidebar*"))
                           (herdr-core--render-sidebar-buffer
                            (get-buffer "*herdr-core-sidebar*")
                            herdr-core--terminals-cache)
                           (herdr-core--enforce-sidebar-width)))))))

(defun herdr-core--fetch-terminal-detail-async (addr)
  "Fetch `hc get --json ADDR' asynchronously into the detail cache."
  (when (and (stringp addr)
             (not (string-empty-p addr))
             (not (gethash addr herdr-core--terminal-details-inflight)))
    (puthash addr t herdr-core--terminal-details-inflight)
    (herdr-core--run-cli-async
     (list "get" "--json" addr)
     (lambda (full)
       (remhash addr herdr-core--terminal-details-inflight)
       (when full
         (puthash addr (cons (float-time) full) herdr-core--terminal-details-cache)
         (herdr-core--schedule-sidebar-rerender))))))

(defconst herdr-core--shell-names
  '("zsh" "bash" "fish" "sh" "dash" "ksh" "tcsh" "csh" "nu" "pwsh")
  "Shell executable basenames considered inactive when idle at a prompt.")

(defun herdr-core--normalize-proc-name (name)
  "Normalize process NAME by stripping directory path and leading `-'."
  (when (and (stringp name) (not (string-empty-p name)))
    (let ((base (file-name-nondirectory name)))
      (if (string-prefix-p "-" base)
          (substring base 1)
        base))))

(defun herdr-core--terminal-inactive-p (term)
  "Return non-nil if TERM is inactive (finished, or shell with no child process).
Uses `foreground' process info from `hc get' when available, falling back to
the `agent' field from `hc ls'."
  (let* ((state (cdr (assoc 'state term)))
         (fg (cdr (assoc 'foreground term)))
         (root-pid (cdr (assoc 'pid term))))
    (cond
     ((string= state "finished") t)
     ((and fg (listp fg))
      (let* ((fg-argv (cdr (assoc 'argv fg)))
             (fg-argv0 (cond ((vectorp fg-argv)
                              (and (> (length fg-argv) 0) (aref fg-argv 0)))
                             ((listp fg-argv) (car fg-argv))))
             (fg-name (herdr-core--normalize-proc-name
                       (or (cdr (assoc 'name fg)) fg-argv0)))
             (fg-pid (cdr (assoc 'pid fg))))
        (and fg-name
             (member fg-name herdr-core--shell-names)
             (or (null root-pid) (null fg-pid) (equal fg-pid root-pid))
             t)))
     (t
      (let ((agent (herdr-core--normalize-proc-name (cdr (assoc 'agent term)))))
        (and agent (member agent herdr-core--shell-names) t))))))

(defun herdr-core--merge-terminal-detail (term)
  "Enrich `hc ls' record TERM with cached `hc get' details without blocking.
If cached details are missing or stale, schedules an asynchronous fetch and
returns the best data currently available."
  (let ((addr (cdr (assoc 'address term))))
    (cond
     ((or (null addr) (assoc 'labels term))
      (when (and addr (assoc 'labels term))
        (puthash addr (cons (float-time) term) herdr-core--terminal-details-cache))
      term)
     (t
      (let* ((entry (gethash addr herdr-core--terminal-details-cache))
             (now (float-time))
             (fresh-agent (herdr-core--normalize-proc-name (cdr (assoc 'agent term))))
             (fg-stale (and entry
                            (cdr (assoc 'foreground (cdr entry)))
                            fresh-agent
                            (not (eq (and (member fresh-agent herdr-core--shell-names) t)
                                     (and (herdr-core--terminal-inactive-p (cdr entry)) t)))))
             (stale (or (null entry)
                        fg-stale
                        (>= (- now (car entry)) herdr-core--detail-cache-ttl))))
        (when stale
          (herdr-core--fetch-terminal-detail-async addr))
        (if (null entry)
            term
          ;; Overlay fresh `hc ls' fields onto the cached full `hc get' record.
          (let ((merged (copy-alist (cdr entry))))
            (dolist (k '(status state turn cwd name agent))
              (when-let* ((pair (assoc k term)))
                (setf (alist-get k merged) (cdr pair))))
            (when fg-stale
              (setq merged (assq-delete-all 'foreground merged)))
            merged)))))))

(defun herdr-core--terminal-label (term key)
  "Return string value of label KEY on TERM alist, or nil."
  (let* ((labels (cdr (assoc 'labels term)))
         (sym (if (symbolp key) key (intern key)))
         (val (and (listp labels) (cdr (assoc sym labels)))))
    (and (stringp val) (not (string-empty-p val)) val)))

(defun herdr-core--terminal-project (term)
  "Determine the project name for TERM from its `project' label or `cwd'."
  (or (herdr-core--terminal-label term 'project)
      (let ((cwd (or (cdr (assoc 'cwd (cdr (assoc 'foreground term))))
                     (cdr (assoc 'cwd term)))))
        (and (stringp cwd)
             (not (string-empty-p cwd))
             (file-name-nondirectory (directory-file-name cwd))))
      "default"))

(defun herdr-core--terminal-cwd (term)
  "Return the effective working directory for TERM."
  (or (cdr (assoc 'cwd (cdr (assoc 'foreground term))))
      (cdr (assoc 'cwd term))
      default-directory))

(defun herdr-core--terminal-agent-p (term &optional agent-type)
  "Return non-nil if TERM is running AGENT-TYPE (or any coding agent)."
  (let ((agent (or (cdr (assoc 'agent term)) ""))
        (app-label (herdr-core--terminal-label term 'app))
        (title (or (cdr (assoc 'title term)) "")))
    (if agent-type
        (let ((aliases (if (member agent-type '("agy" "antigravity"))
                           '("agy" "antigravity")
                         (list agent-type))))
          (or (member agent aliases)
              (member app-label aliases)
              (seq-some (lambda (a)
                          (or (string-prefix-p (concat a " ") title)
                              (string= title a)))
                        aliases)))
      (or (not (member agent '("zsh" "bash" "fish" "sh" "nu" "")))
          (not (null app-label))))))

(defun herdr-core--sidebar-inactive-count ()
  "Return the number of inactive sessions currently cached."
  (let ((count 0))
    (dolist (term herdr-core--terminals-cache)
      (when (herdr-core--terminal-inactive-p
             (herdr-core--merge-terminal-detail term))
        (setq count (1+ count))))
    count))

(defun herdr-core--format-status (status)
  "Return a cons cell of (EMOJI . FACE) for OSC 7501 STATUS."
  (let ((s (if (symbolp status) (symbol-name status) (or status ""))))
    (cond
     ((string= s "working") '("🏃" . warning))
     ((string= s "blocked") '("🛑" . error))
     ((string= s "error")   '("❌" . error))
     ((string= s "done")    '("✨" . font-lock-constant-face))
     ((string= s "idle")    '("💤" . success))
     (t                     '("💤" . success)))))

(defun herdr-core--effective-status (term)
  "Return normalized status string for TERM.
Handles both `hc ls --json' (where `status' is a string) and
`hc get --json' (where `status' is an alist with a `state' key)."
  (let* ((raw-st (cdr (assoc 'status term)))
         (st (if (listp raw-st)
                 (cdr (assoc 'state raw-st))
               raw-st))
         (state (cdr (assoc 'state term))))
    (cond
     ((and (stringp st) (not (string-empty-p st))) st)
     ((string= state "finished") "finished")
     (t "idle"))))

;; --- Session Persistence & Reboot Resurrection ---

(defun herdr-core--resurrect-excluded-p (item)
  "Return non-nil if terminal or session ITEM is excluded from resurrection.
Excludes automated polish/deps loops configured via
`herdr-core-resurrect-excluded-apps' or matching polish/deps role or name."
  (let ((app (or (herdr-core--terminal-label item 'app)
                 (cdr (assoc 'app item))))
        (role (or (herdr-core--terminal-label item 'role)
                  (cdr (assoc 'role item))))
        (name (cdr (assoc 'name item))))
    (or (and (stringp app)
             (member app herdr-core-resurrect-excluded-apps))
        (and (stringp role)
             (or (string-prefix-p "polish:" role)
                 (string-prefix-p "deps:" role)))
        (and (stringp name)
             (string-prefix-p "polish-" name)))))

(defun herdr-core--resurrect-command (app session-id)
  "Return the shell command string to resume APP with SESSION-ID."
  (let ((cmd (if (or (null app)
                     (string-empty-p app)
                     (member app '("agy" "antigravity"))
                     (member (herdr-core--normalize-proc-name app)
                             herdr-core--shell-names))
                 "agy"
               app)))
    (if (and (string= cmd "agy")
             (stringp session-id)
             (not (string-empty-p session-id)))
        (format "agy --resume %s" (shell-quote-argument session-id))
      cmd)))

(defun herdr-core--resurrect-in-shell (addr cmd)
  "Send resume command CMD to bare shell terminal ADDR via `hc send'.
Returns non-nil when `hc send' exits cleanly."
  (= 0 (call-process herdr-core-executable nil nil nil "send" addr cmd)))

(defun herdr-core--collect-resurrectable-sessions (&optional terminals)
  "Collect a list of session alists for live, active agent TERMINALS.
Skips inactive bare shells and excluded apps (such as polish loops) so
post-reboot bare shells never overwrite saved pre-reboot sessions."
  (let ((terms (or terminals (herdr-core-terminal-list)))
        (backend (herdr-core--get-backend))
        (entries nil))
    (dolist (term terms)
      (when (string= (or (cdr (assoc 'state term)) "live") "live")
        (let* ((addr (cdr (assoc 'address term)))
               (full (herdr-core--merge-terminal-detail term)))
          (unless (or (herdr-core--terminal-inactive-p full)
                      (herdr-core--resurrect-excluded-p full))
            (let* ((project (herdr-core--terminal-project full))
                   (cwd (herdr-core--terminal-cwd full))
                   (name (cdr (assoc 'name full)))
                   (role (herdr-core--terminal-label full 'role))
                   (raw-app (or (herdr-core--terminal-label full 'app)
                                (cdr (assoc 'agent full))
                                (and backend (herdr-core-backend-agent-name backend))
                                "agy"))
                   (app (if (or (string= raw-app "antigravity")
                                (member (herdr-core--normalize-proc-name raw-app)
                                        herdr-core--shell-names))
                            "agy"
                          raw-app))
                   (sid-fn (and backend (herdr-core-backend-get-session-id backend)))
                   ;; Prefer live backend session discovery (`lsof') over cached label.
                   (session-id (or (and sid-fn (ignore-errors (funcall sid-fn full)))
                                   (herdr-core--terminal-label full 'agy_session))))
              (when (and session-id (stringp addr) (not (string-empty-p session-id)))
                ;; Keep `agy_session' label synced on the hc terminal asynchronously.
                (unless (equal (herdr-core--terminal-label full 'agy_session) session-id)
                  (when-let* ((cached (gethash addr herdr-core--terminal-details-cache)))
                    (let* ((rec (copy-alist (cdr cached)))
                           (labels (copy-alist (cdr (assoc 'labels rec)))))
                      (setf (alist-get 'agy_session labels) session-id)
                      (setf (alist-get 'labels rec) labels)
                      (puthash addr (cons (car cached) rec) herdr-core--terminal-details-cache)))
                  (ignore-errors
                    (make-process
                     :name (format "hc-label-%s" addr)
                     :buffer nil
                     :command (list herdr-core-executable "label" addr
                                    (format "agy_session=%s" session-id))
                     :noquery t)))
                (push `((address . ,addr)
                        (name . ,name)
                        (project . ,project)
                        (role . ,role)
                        (cwd . ,cwd)
                        (app . ,app)
                        (session_id . ,session-id))
                      entries)))))))
    (nreverse entries)))

(defun herdr-core--persist-sessions (&optional terminals)
  "Save live agent session metadata to `herdr-core-sessions-file'."
  (when herdr-core-sessions-file
    (let ((entries (herdr-core--collect-resurrectable-sessions terminals)))
      (when (and entries (not (equal entries herdr-core--last-persisted-sessions)))
        (ignore-errors
          (make-directory (file-name-directory herdr-core-sessions-file) t)
          (let ((json-encoding-pretty-print t))
            (with-temp-file herdr-core-sessions-file
              (insert (json-encode `((version . 1)
                                     (sessions . ,(vconcat entries)))))))
          (setq herdr-core--last-persisted-sessions entries))))))

(defun herdr-core--build-resurrect-args (entry &optional omit-name)
  "Build `hc run' CLI argument list to spawn a `--keep' shell for ENTRY.
When OMIT-NAME is non-nil, omit `--name' to avoid colliding with an
existing live terminal."
  (let* ((project (or (cdr (assoc 'project entry)) "default"))
         (cwd (or (cdr (assoc 'cwd entry)) (getenv "HOME")))
         (name (unless omit-name (cdr (assoc 'name entry))))
         (role (cdr (assoc 'role entry)))
         (raw-app (or (cdr (assoc 'app entry)) "agy"))
         (app (if (string= raw-app "antigravity") "agy" raw-app))
         (session-id (cdr (assoc 'session_id entry)))
         (args (list "run" "--bg" "--keep" "--no-parent" "--json"
                     "--cwd" (expand-file-name cwd)
                     "--label" (format "project=%s" project)
                     "--label" (format "app=%s" app))))
    (when (and name (not (string-empty-p name)))
      (setq args (append args (list "--name" name))))
    (when (and role (not (string-empty-p role)))
      (setq args (append args (list "--label" (format "role=%s" role)))))
    (when (and session-id (not (string-empty-p session-id)))
      (setq args (append args (list "--label" (format "agy_session=%s" session-id)))))
    args))

(defun herdr-core--find-matching-inactive-shell (entry inactive-shells)
  "Find a matching `(ADDR . TERM)' cell in INACTIVE-SHELLS for saved ENTRY.
Matches by `agy_session' label first, then by `name' and normalized `cwd'."
  (let* ((sid (cdr (assoc 'session_id entry)))
         (name (cdr (assoc 'name entry)))
         (cwd (and (cdr (assoc 'cwd entry))
                   (directory-file-name (expand-file-name (cdr (assoc 'cwd entry)))))))
    (or (and sid
             (seq-find (lambda (cell)
                         (equal (herdr-core--terminal-label (cdr cell) 'agy_session) sid))
                       inactive-shells))
        (and name (not (string-empty-p name)) cwd
             (seq-find (lambda (cell)
                         (let* ((term (cdr cell))
                                (t-name (cdr (assoc 'name term)))
                                (t-cwd (herdr-core--terminal-cwd term))
                                (t-norm (and t-cwd
                                             (directory-file-name (expand-file-name t-cwd)))))
                           (and (equal t-name name)
                                (equal t-norm cwd))))
                       inactive-shells)))))

;;;###autoload
(defun herdr-core-resurrect (&optional include-all-labeled)
  "Resurrect saved `herdr-core' agent sessions after a reboot.
Sessions already running in an active terminal are skipped.  When `hc --keep'
has already recovered a terminal as a bare shell, resumes the agent in place
via `hc send' so existing windows, labels, and shell aliases are preserved.
Otherwise spawns a new `--keep' shell and resumes inside it.
Polish/deps loop windows are skipped.
With prefix arg INCLUDE-ALL-LABELED (or when `herdr-core-sessions-file' is
missing), also resumes any other live inactive shell carrying an
`agy_session' label."
  (interactive "P")
  (let* ((has-file (and herdr-core-sessions-file
                        (file-readable-p herdr-core-sessions-file)))
         (data (when has-file
                 (with-temp-buffer
                   (insert-file-contents herdr-core-sessions-file)
                   (herdr-core--parse-json (buffer-string)))))
         (sessions (cdr (assoc 'sessions data)))
         (backend (herdr-core--get-backend))
         (sid-fn (and backend (herdr-core-backend-get-session-id backend)))
         (live-terms (herdr-core-terminal-list))
         (active-sids nil)
         (inactive-shells nil)
         (used-names nil)
         (resumed-sids nil)
         (in-place 0)
         (spawned 0))
    (dolist (t-item live-terms)
      (let* ((addr (cdr (assoc 'address t-item)))
             (full (or (and addr (herdr-core-terminal-get addr)) t-item))
             (t-name (cdr (assoc 'name full))))
        (when (and (stringp t-name) (not (string-empty-p t-name)))
          (push t-name used-names))
        (if (herdr-core--terminal-inactive-p full)
            (when (and addr
                       (string= (or (cdr (assoc 'state full)) "live") "live")
                       (not (herdr-core--resurrect-excluded-p full)))
              (push (cons addr full) inactive-shells))
          (let ((sid (or (and sid-fn (ignore-errors (funcall sid-fn full)))
                         (herdr-core--terminal-label full 'agy_session))))
            (when sid
              (push sid active-sids))))))
    (setq inactive-shells (nreverse inactive-shells))
    (when (and (not has-file)
               (not (seq-some (lambda (cell)
                                (herdr-core--terminal-label (cdr cell) 'agy_session))
                              inactive-shells)))
      (user-error "No saved herdr-core session file found at %s" herdr-core-sessions-file))
    ;; Pass 1: Resurrect saved sessions (in place if `--keep' shell exists, else spawn).
    (dolist (entry sessions)
      (unless (herdr-core--resurrect-excluded-p entry)
        (let* ((sid (cdr (assoc 'session_id entry)))
               (app (or (cdr (assoc 'app entry)) "agy"))
               (name (cdr (assoc 'name entry))))
          (unless (and sid (or (member sid active-sids)
                               (member sid resumed-sids)))
            (let ((match (herdr-core--find-matching-inactive-shell entry inactive-shells))
                  (cmd (herdr-core--resurrect-command app sid)))
              (if match
                  (let ((addr (car match))
                        (shell-full (cdr match)))
                    (setq inactive-shells (delq match inactive-shells))
                    (when (and sid (not (equal (herdr-core--terminal-label shell-full 'agy_session) sid)))
                      (ignore-errors
                        (call-process herdr-core-executable nil nil nil
                                      "label" addr (format "agy_session=%s" sid))))
                    (when (herdr-core--resurrect-in-shell addr cmd)
                      (setq in-place (1+ in-place))
                      (when sid (push sid resumed-sids))))
                (let* ((omit-name (and name (member name used-names)))
                       (args (herdr-core--build-resurrect-args entry omit-name))
                       (res (herdr-core--run-cli args))
                       (new-addr (or (cdr (assoc 'address res))
                                     (cdr (assoc 'address (cdr (assoc 'terminal res)))))))
                  (when new-addr
                    (when (and name (not omit-name))
                      (push name used-names))
                    (when (herdr-core--resurrect-in-shell new-addr cmd)
                      (setq spawned (1+ spawned))
                      (when sid (push sid resumed-sids)))))))))))
    ;; Pass 2: Fallback (or prefix arg) — resume any remaining labeled bare shells.
    (when (or include-all-labeled (null sessions))
      (dolist (cell inactive-shells)
        (let* ((addr (car cell))
               (shell-full (cdr cell))
               (sid (herdr-core--terminal-label shell-full 'agy_session))
               (app (or (herdr-core--terminal-label shell-full 'app) "agy")))
          (when (and sid
                     (not (member sid active-sids))
                     (not (member sid resumed-sids)))
            (when (herdr-core--resurrect-in-shell
                   addr (herdr-core--resurrect-command app sid))
              (setq in-place (1+ in-place))
              (push sid resumed-sids))))))
    (herdr-core-terminal-list)
    (herdr-core-sidebar-refresh)
    (let ((total (+ in-place spawned)))
      (message "Herdr Core: Resurrected %d session(s) (%d in place, %d spawned)."
               total in-place spawned))))

;; --- Active Terminal Dispatcher & Send Pipeline ---

(defun herdr-core--get-active-terminal-id ()
  "Determine the active `hc' terminal address (e.g. \"t1\")."
  (or (and (bound-and-true-p herdr-core--buffer-terminal-id)
           herdr-core--buffer-terminal-id)
      (when (eq major-mode 'herdr-core-sidebar-mode)
        (get-text-property (point) 'herdr-core-address))
      (let* ((terms (or herdr-core--terminals-cache (herdr-core-terminal-list)))
             (proj-name (herdr-core--project-name)))
        (or (and herdr-core--focused-terminal-id
                 (seq-some (lambda (it)
                             (and (string= (cdr (assoc 'address it))
                                           herdr-core--focused-terminal-id)
                                  herdr-core--focused-terminal-id))
                           terms))
            (and proj-name
                 (let ((match (seq-find (lambda (it)
                                          (string= (herdr-core--terminal-project it) proj-name))
                                        terms)))
                   (and match (cdr (assoc 'address match)))))
            (and terms (cdr (assoc 'address (car terms))))))))

(defun herdr-core--send-async (terminal-id text &optional on-success)
  "Asynchronously run `hc send -- TERMINAL-ID TEXT' without blocking Emacs.
If ON-SUCCESS is non-nil, call it with no arguments after a zero exit."
  (make-process
   :name (format "hc-send-%s" terminal-id)
   :buffer nil
   :command (list herdr-core-executable "send" "--" terminal-id text)
   :noquery t
   :sentinel (lambda (p _event)
               (when (eq (process-status p) 'exit)
                 (if (zerop (process-exit-status p))
                     (if on-success
                         (funcall on-success)
                       (message "Sent to hc terminal %s." terminal-id))
                   (message "herdr-core: failed to send to %s (exit %d)"
                            terminal-id (process-exit-status p)))))))

(defun herdr-core--send-to-terminal (terminal-id text &optional execute-p)
  "Send TEXT to TERMINAL-ID in `herdr-core'.
When EXECUTE-P is non-nil, asynchronously run `hc send <terminal-id> <text>'
\(which pastes and presses Enter).  When EXECUTE-P is nil, send text to the
attached `ghostel' buffer if live."
  (if execute-p
      (progn
        (herdr-core--send-async terminal-id text)
        t)
    (let ((buf (herdr-core--find-terminal-buffer terminal-id)))
      (if (and buf (fboundp 'ghostel-send-string))
          (with-current-buffer buf
            (ghostel-send-string text)
            t)
        (user-error
         "Terminal %s is not attached in a ghostel buffer; pass prefix arg to execute via `hc send'"
         terminal-id)))))

(defun herdr-core--prompt-target-terminal (&optional prompt)
  "Return the target `hc' terminal ID, prompting if needed.
Defaults to the last focused / project-matching terminal."
  (or (and (bound-and-true-p herdr-core--buffer-terminal-id)
           herdr-core--buffer-terminal-id)
      (when (eq major-mode 'herdr-core-sidebar-mode)
        (get-text-property (point) 'herdr-core-address))
      (herdr-core--select-terminal-target
       (or prompt "Target terminal")
       nil nil
       (herdr-core--get-active-terminal-id))))

;;;###autoload
(defun herdr-core-send-region (start end &optional run)
  "Send selected region START..END to a `herdr-core' terminal.
With prefix RUN, submit it immediately."
  (interactive "r\nP")
  (let ((tid (herdr-core--prompt-target-terminal "Send region to"))
        (text (buffer-substring-no-properties start end)))
    (if (not tid)
        (user-error "No active herdr-core terminal found")
      (if (herdr-core--send-to-terminal tid text run)
          (message "Sent region to hc terminal %s (%s)." tid (if run "executed" "pasted"))
        (error "Failed to send text to hc terminal %s" tid)))))

;;;###autoload
(defun herdr-core-paste (&optional run)
  "Paste current `kill-ring' entry to a `herdr-core' terminal.
With prefix RUN, submit it immediately."
  (interactive "P")
  (let ((tid (herdr-core--prompt-target-terminal "Paste to"))
        (text (current-kill 0)))
    (if (not tid)
        (user-error "No active herdr-core terminal found")
      (if (herdr-core--send-to-terminal tid text run)
          (message "Pasted clipboard to hc terminal %s (%s)." tid (if run "executed" "pasted"))
        (error "Failed to paste to hc terminal %s" tid)))))

;; --- Per-Terminal Native Ghostel Buffers ---

(defun herdr-core--buffer-name (term-or-id &optional project-override)
  "Return the canonical Emacs buffer name for TERM-OR-ID."
  (if (stringp term-or-id)
      (let* ((term (or (seq-find (lambda (it)
                                   (string= (cdr (assoc 'address it)) term-or-id))
                                 herdr-core--terminals-cache)
                       (herdr-core-terminal-get term-or-id)))
             (proj (or project-override
                       (and term (herdr-core--terminal-project term))
                       "hc"))
             (name (or (and term (herdr-core--terminal-label term 'role))
                       (and term (cdr (assoc 'name term))))))
        (if (and name (not (string-empty-p name)))
            (format "*hc:%s/%s (%s)*" proj name term-or-id)
          (format "*hc:%s (%s)*" proj term-or-id)))
    (let* ((addr (cdr (assoc 'address term-or-id)))
           (proj (or project-override (herdr-core--terminal-project term-or-id)))
           (name (or (herdr-core--terminal-label term-or-id 'role)
                     (cdr (assoc 'name term-or-id)))))
      (if (and name (not (string-empty-p name)))
          (format "*hc:%s/%s (%s)*" proj name addr)
        (format "*hc:%s (%s)*" proj addr)))))

(defun herdr-core--find-terminal-buffer (terminal-id)
  "Find an existing live Emacs buffer attached to TERMINAL-ID."
  (seq-find (lambda (b)
              (with-current-buffer b
                (and (bound-and-true-p herdr-core--buffer-terminal-id)
                     (string= herdr-core--buffer-terminal-id terminal-id))))
            (buffer-list)))

(defun herdr-core-terminal--copy-or-readonly-p ()
  "Return non-nil when the current `ghostel' buffer is in copy/emacs mode."
  (or (memq (bound-and-true-p ghostel--input-mode) '(copy emacs))
      (and buffer-read-only
           (not (memq (bound-and-true-p ghostel--input-mode) '(semi-char char))))))

(defun herdr-core-terminal-send-page-key ()
  "Forward Page Up / Page Down events to the `ghostel'/`hc' process.
Overrides global minor modes (such as `pixel-scroll-precision-mode') that
would otherwise intercept `<prior>' and `<next>' before `ghostel' sees them.
In `ghostel' copy/emacs read-only mode, falls back to Emacs scrolling."
  (interactive)
  (let ((base (event-basic-type last-command-event)))
    (cond
     ((herdr-core-terminal--copy-or-readonly-p)
      (if (eq base 'prior)
          (scroll-down-command)
        (scroll-up-command)))
     ((fboundp 'ghostel--send-event)
      (ghostel--send-event))
     ((fboundp 'ghostel-send-key)
      (ghostel-send-key (if (eq base 'prior) "prior" "next")))
     (t
      (user-error "Cannot forward key: `ghostel' is not loaded")))))

(defvar herdr-core-terminal-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-g") #'keyboard-quit)
    (define-key map (kbd "C-x k") #'herdr-core-buffer-kill-terminal)
    (define-key map (kbd "C-c C-s") #'herdr-core-toggle-sidebar-focus)
    (define-key map (kbd "H-M-c") #'herdr-core-toggle-sidebar-focus)
    (define-key map (kbd "C-x h") #'herdr-core-focus-sidebar)
    (define-key map (kbd "C-x <left>") #'herdr-core-focus-sidebar)
    (define-key map (kbd "C-x n") #'herdr-core-next-session)
    (define-key map (kbd "C-x <down>") #'herdr-core-next-session)
    (define-key map (kbd "C-x p") #'herdr-core-prev-session)
    (define-key map (kbd "C-x <up>") #'herdr-core-prev-session)
    (define-key map (kbd "M-o") #'herdr-core-toggle-sidebar-focus)
    (define-key map (kbd "C-c C-p") #'herdr-core-prompt-open)
    ;; Ensure Page Up / Page Down reach ghostel/herdr instead of being
    ;; intercepted by global minor modes (e.g. `pixel-scroll-precision-mode').
    (dolist (key '("<prior>" "<next>"
                   "S-<prior>" "S-<next>"
                   "C-<prior>" "C-<next>"
                   "M-<prior>" "M-<next>"))
      (define-key map (kbd key) #'herdr-core-terminal-send-page-key))
    map)
  "Keymap for `herdr-core-terminal-mode'.")

(define-minor-mode herdr-core-terminal-mode
  "Buffer-local minor mode for `herdr-core' `ghostel' terminal buffers."
  :init-value nil
  :lighter nil
  :keymap herdr-core-terminal-mode-map)

(defun herdr-core--setup-terminal-buffer-keys ()
  "Configure buffer-local keys inside a native `*hc:...*' `ghostel' buffer."
  (when (bound-and-true-p herdr-core--buffer-terminal-id)
    (herdr-core-terminal-mode 1)
    (setq-local minor-mode-overriding-map-alist
                (cons (cons 'herdr-core-terminal-mode herdr-core-terminal-mode-map)
                      (assq-delete-all 'herdr-core-terminal-mode
                                       minor-mode-overriding-map-alist)))))

(defun herdr-core--ensure-terminal-buffer (terminal-id &optional project-label display-window no-select)
  "Ensure a native `ghostel' buffer exists and is attached to TERMINAL-ID.
When DISPLAY-WINDOW is non-nil, display the buffer in DISPLAY-WINDOW before
spawning `ghostel-exec' so the PTY is sized to that window immediately.
When NO-SELECT is non-nil, keep the currently selected window focused."
  (let* ((existing (herdr-core--find-terminal-buffer terminal-id))
         (buf-name (herdr-core--buffer-name terminal-id project-label))
         (buf (or existing (get-buffer-create buf-name)))
         (orig-win (selected-window)))
    (when (and display-window (window-live-p display-window))
      (select-window display-window no-select)
      (switch-to-buffer buf))
    (with-current-buffer buf
      (unless (string= (buffer-name buf) buf-name)
        (ignore-errors (rename-buffer buf-name t)))
      (setq-local herdr-core--buffer-terminal-id terminal-id)
      (when project-label
        (setq-local herdr-core--buffer-project project-label))
      (when (and (fboundp 'ghostel-exec)
                 (not (and (boundp 'ghostel--process)
                           (buffer-local-value 'ghostel--process buf)
                           (process-live-p (buffer-local-value 'ghostel--process buf)))))
        (ghostel-exec buf herdr-core-executable (list "attach" terminal-id)))
      (setq-local herdr-core--buffer-terminal-id terminal-id)
      (when project-label
        (setq-local herdr-core--buffer-project project-label))
      (herdr-core--setup-terminal-buffer-keys))
    (when (and no-select (window-live-p orig-win))
      (select-window orig-win))
    buf))

(defun herdr-core--main-terminal-window (&optional frame)
  "Return the non-sidebar window in FRAME (or selected frame) for terminal display."
  (or (seq-find (lambda (w)
                  (and (not (window-parameter w 'window-side))
                       (not (string= (buffer-name (window-buffer w))
                                     "*herdr-core-sidebar*"))))
                (window-list frame 'no-minibuf))
      (frame-selected-window (or frame (selected-frame)))))

;;;###autoload
(defun herdr-core-attach (terminal-id &optional frame no-select)
  "Attach and display `herdr-core' TERMINAL-ID in a native `ghostel' buffer.
When NO-SELECT is non-nil, do not move focus to the terminal window."
  (interactive
   (let* ((terms (herdr-core-terminal-list))
          (choices (mapcar (lambda (t-item)
                             (let ((addr (cdr (assoc 'address t-item)))
                                   (proj (herdr-core--terminal-project t-item)))
                               (cons (format "%s — %s" addr proj) addr)))
                           terms))
          (sel (completing-read "Attach hc terminal: " (mapcar #'car choices) nil t)))
     (list (cdr (assoc sel choices)))))
  (when (and terminal-id (not (string-empty-p terminal-id)))
    (setq herdr-core--focused-terminal-id terminal-id)
    (let* ((target-frame (or frame (herdr-core-get-separate-frame) (selected-frame)))
           (win (herdr-core--main-terminal-window target-frame))
           (buf (herdr-core--ensure-terminal-buffer terminal-id nil win no-select)))
      (herdr-core--sidebar-update-focus)
      buf)))

;; --- Native Emacs Splits & Terminal Lifecycle ---

(defun herdr-core--spawn-agent-terminal (label cwd &optional role agent-name no-focus)
  "Spawn a new background `hc' agent terminal in CWD for project LABEL.
Return the new terminal address (e.g. \"t3\").
When NO-FOCUS is non-nil, preserve `herdr-core--focused-terminal-id'."
  (let* ((backend (herdr-core--get-backend))
         (agent-cmd (if backend (herdr-core-backend-agent-name backend) "agy"))
         (args (list "run" "--bg" "--keep" "--json"
                     "--cwd" (expand-file-name cwd)
                     "--label" (format "project=%s" label)
                     "--label" (format "app=%s" agent-cmd))))
    (when (and role (not (string-empty-p role)))
      (setq args (append args (list "--label" (format "role=%s" role)))))
    (when (and agent-name (not (string-empty-p agent-name)))
      (setq args (append args (list "--name" (herdr-core--sanitize-name agent-name)))))
    (setq args (append args (list agent-cmd)))
    (let* ((res (herdr-core--run-cli args))
           (addr (or (cdr (assoc 'address res))
                     (cdr (assoc 'address (cdr (assoc 'terminal res)))))))
      (when addr
        (unless no-focus
          (setq herdr-core--focused-terminal-id addr))
        (herdr-core-terminal-list)
        (herdr-core-sidebar-refresh))
      addr)))

(defun herdr-core--split-terminal (split-fn direction-label)
  "Spawn a sibling `hc' terminal and display it in a split created by SPLIT-FN.
DIRECTION-LABEL is used in the status message (e.g. \"right\" or \"bottom\")."
  (let* ((cur-term (and (bound-and-true-p herdr-core--buffer-terminal-id)
                        (herdr-core-terminal-get herdr-core--buffer-terminal-id)))
         (proj (or (and cur-term (herdr-core--terminal-project cur-term))
                   (bound-and-true-p herdr-core--buffer-project)
                   (herdr-core--project-name)
                   "default"))
         (cwd (or (and cur-term (herdr-core--terminal-cwd cur-term))
                  (herdr-core--project-root)
                  default-directory))
         (addr (herdr-core--spawn-agent-terminal proj cwd)))
    (if (not addr)
        (error "Failed to spawn sibling herdr-core terminal")
      (let ((new-win (funcall split-fn)))
        (herdr-core--ensure-terminal-buffer addr proj new-win)
        (message "Herdr Core: Spawned sibling terminal %s in %s split."
                 addr direction-label)))))

(defun herdr-core-buffer-split-right ()
  "Split the current Emacs window right and spawn a sibling `hc' terminal."
  (interactive)
  (herdr-core--split-terminal #'split-window-right "right"))

(defun herdr-core-buffer-split-down ()
  "Split the current Emacs window below and spawn a sibling `hc' terminal."
  (interactive)
  (herdr-core--split-terminal #'split-window-below "bottom"))

(defun herdr-core--delete-terminal (tid)
  "Kill and remove `hc' terminal TID, killing its Emacs buffer if open.
Returns non-nil if TID was the previously focused terminal."
  (call-process herdr-core-executable nil nil nil "kill" tid)
  (ignore-errors
    (call-process herdr-core-executable nil nil nil "rm" tid))
  (remhash tid herdr-core--terminal-details-cache)
  (let* ((buf (herdr-core--find-terminal-buffer tid))
         (was-focused (and herdr-core--focused-terminal-id
                           (string= herdr-core--focused-terminal-id tid))))
    (when was-focused
      (setq herdr-core--focused-terminal-id nil))
    (when (buffer-live-p buf)
      (kill-buffer buf))
    was-focused))

(defun herdr-core-buffer-kill-terminal ()
  "Kill the `hc' terminal attached to the current buffer (or at point in sidebar)."
  (interactive)
  (let ((tid (herdr-core--get-active-terminal-id)))
    (if (not tid)
        (user-error "No active herdr-core terminal found")
      (when (y-or-n-p (format "Kill herdr-core terminal %s? " tid))
        (let* ((buf (herdr-core--find-terminal-buffer tid))
               (buf-win (and (buffer-live-p buf) (get-buffer-window buf t)))
               (was-focused (herdr-core--delete-terminal tid)))
          (let* ((terms (herdr-core-terminal-list))
                 (next-tid (and terms (cdr (assoc 'address (car terms))))))
            (when (and was-focused next-tid)
              (setq herdr-core--focused-terminal-id next-tid)
              (when (and buf-win (window-live-p buf-win))
                (herdr-core--ensure-terminal-buffer next-tid nil buf-win)))
            (herdr-core-sidebar-refresh)))
        (message "Herdr Core: Killed terminal %s." tid)))))

;;;###autoload
(defun herdr-core-sidebar-kill-inactive (&optional no-confirm)
  "Identify and delete all inactive `herdr-core' sessions.
A session is considered inactive when it has finished or its shell has no
foreground child process running.  When NO-CONFIRM is non-nil (or called
with prefix arg), skip the confirmation prompt."
  (interactive "P")
  (let* ((terms (herdr-core-terminal-list t))
         (inactive nil))
    (dolist (t-item terms)
      (let* ((addr (cdr (assoc 'address t-item)))
             (full (or (and addr (herdr-core-terminal-get addr)) t-item)))
        (when (and addr (herdr-core--terminal-inactive-p full))
          (push (cons addr full) inactive))))
    (setq inactive (nreverse inactive))
    (if (null inactive)
        (message "Herdr Core: No inactive sessions found.")
      (let* ((count (length inactive))
             (preview-items (seq-take inactive 5))
             (labels (mapcar (lambda (pair)
                               (let* ((addr (car pair))
                                      (term (cdr pair))
                                      (label (or (herdr-core--terminal-label term 'role)
                                                 (cdr (assoc 'name term))
                                                 (herdr-core--terminal-project term))))
                                 (format "%s (%s)" addr label)))
                             preview-items))
             (summary (concat (string-join labels ", ")
                              (if (> count 5)
                                  (format ", +%d more" (- count 5))
                                ""))))
        (when (or no-confirm
                  (y-or-n-p (format "Kill %d inactive session(s) [%s]? "
                                    count summary)))
          (let ((focused-buf-win
                 (when-let* ((fid herdr-core--focused-terminal-id)
                             (fbuf (herdr-core--find-terminal-buffer fid)))
                   (and (buffer-live-p fbuf) (get-buffer-window fbuf t))))
                (any-was-focused nil))
            (dolist (pair inactive)
              (when (herdr-core--delete-terminal (car pair))
                (setq any-was-focused t)))
            (let* ((remaining (herdr-core-terminal-list))
                   (next-tid (and remaining (cdr (assoc 'address (car remaining))))))
              (when (and any-was-focused next-tid)
                (setq herdr-core--focused-terminal-id next-tid)
                (when (and focused-buf-win (window-live-p focused-buf-win))
                  (herdr-core--ensure-terminal-buffer next-tid nil focused-buf-win t)))
              (herdr-core-sidebar-refresh t)
              (when-let* ((sbuf (get-buffer "*herdr-core-sidebar*"))
                          (swin (get-buffer-window sbuf t)))
                (when (and herdr-core-sidebar-fit-on-focus
                           (eq swin (selected-window)))
                  (herdr-core-sidebar-fit-width swin))))
            (message "Herdr Core: Killed %d inactive session(s)." count)))))))

;; --- Option A Sidebar UI (*herdr-core-sidebar*) ---

(defvar herdr-core-sidebar-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'herdr-core-sidebar-visit)
    (define-key map (kbd "<right>") #'herdr-core-sidebar-visit)
    (define-key map (kbd "C-<right>") #'herdr-core-sidebar-visit)
    (define-key map (kbd "C-c C-s") #'herdr-core-toggle-sidebar-focus)
    (define-key map (kbd "H-M-c") #'herdr-core-toggle-sidebar-focus)
    (define-key map (kbd "M-o") #'herdr-core-toggle-sidebar-focus)
    (define-key map (kbd "l") #'herdr-core-sidebar-visit)
    (define-key map (kbd "SPC") #'herdr-core-sidebar-preview)
    (define-key map [mouse-1] #'herdr-core-sidebar-mouse-visit)
    (define-key map (kbd "<down>") #'herdr-core-sidebar-next-session)
    (define-key map (kbd "C-n") #'herdr-core-sidebar-next-session)
    (define-key map (kbd "j") #'herdr-core-sidebar-next-session)
    (define-key map (kbd "TAB") #'herdr-core-sidebar-next-session)
    (define-key map (kbd "<up>") #'herdr-core-sidebar-prev-session)
    (define-key map (kbd "C-p") #'herdr-core-sidebar-prev-session)
    (define-key map (kbd "<backtab>") #'herdr-core-sidebar-prev-session)
    (define-key map (kbd "k") #'herdr-core-sidebar-kill-inactive)
    (define-key map (kbd "h") #'herdr-core-sidebar-transient)
    (define-key map (kbd "?") #'herdr-core-sidebar-transient)
    (define-key map (kbd "H") #'herdr-core-transient)
    (define-key map (kbd "f") #'herdr-core-sidebar-fit-width)
    (define-key map (kbd "=") #'herdr-core-sidebar-reset-width)
    (define-key map (kbd "g") #'herdr-core-sidebar-refresh)
    (define-key map (kbd "n") #'herdr-core-create-space)
    (define-key map (kbd "c") #'herdr-core-create-space)
    (define-key map (kbd "+") #'herdr-core-create-space)
    (define-key map (kbd "m") #'herdr-core-prompt-open)
    (define-key map (kbd "r") #'herdr-core-rename-focused-agent)
    (define-key map (kbd "x") #'herdr-core-buffer-kill-terminal)
    (define-key map (kbd "d") #'herdr-core-buffer-kill-terminal)
    (define-key map (kbd "D") #'herdr-core-buffer-kill-terminal)
    (define-key map (kbd "p") #'herdr-core-agy-browse-focused-terminal)
    (define-key map (kbd "a") #'herdr-core-sidebar-browse-artifacts)
    (define-key map (kbd "A") #'herdr-core-agy-browse-all)
    (define-key map (kbd "u") #'herdr-core-agy-browse-rules)
    (define-key map (kbd "R") #'herdr-core-resurrect)
    (define-key map (kbd "q") #'herdr-core-toggle)
    map)
  "Keymap for `herdr-core-sidebar-mode'.")

(defun herdr-core--sidebar-on-kill ()
  "Clean up global sidebar hooks when `*herdr-core-sidebar*' is killed."
  (remove-hook 'window-size-change-functions #'herdr-core--enforce-sidebar-width))

(define-derived-mode herdr-core-sidebar-mode special-mode "Herdr-Core-Sidebar"
  "Major mode for the Herdr Core project & agent sidebar."
  (setq truncate-lines t
        buffer-read-only t
        cursor-type 'bar
        window-size-fixed nil)
  (setq-local window-min-width herdr-core-sidebar-min-width)
  (add-hook 'window-size-change-functions #'herdr-core--enforce-sidebar-width)
  (add-hook 'window-selection-change-functions
            #'herdr-core--sidebar-on-selection-change nil t)
  (add-hook 'kill-buffer-hook #'herdr-core--sidebar-on-kill nil t)
  (hl-line-mode 1))

;;;###autoload
(transient-define-prefix herdr-core-sidebar-transient ()
  "Transient menu for `*herdr-core-sidebar*' commands."
  [:description
   (lambda ()
     (concat (propertize "Herdr Core Sidebar" 'face 'transient-heading) "\n"))
   ["Sessions"
    ("n" "New Session / Space"    herdr-core-create-space)
    ("d" "Delete Session"         herdr-core-buffer-kill-terminal)
    ("k" "Kill Inactive Shells"   herdr-core-sidebar-kill-inactive
     :description (lambda ()
                    (let ((n (herdr-core--sidebar-inactive-count)))
                      (if (> n 0)
                          (format "Kill Inactive Shells (%d)" n)
                        "Kill Inactive Shells"))))
    ("r" "Rename Role"            herdr-core-rename-focused-agent)
    ("R" "Resurrect Sessions"     herdr-core-resurrect)]
   ["Navigate & View"
    ("RET" "Visit Terminal"       herdr-core-sidebar-visit)
    ("SPC" "Preview Terminal"     herdr-core-sidebar-preview)
    ("m"   "Open Prompt"          herdr-core-prompt-open)
    ("f"   "Fit Sidebar Width"    herdr-core-sidebar-fit-width)
    ("="   "Reset Sidebar Width"  herdr-core-sidebar-reset-width)
    ("g"   "Refresh"              herdr-core-sidebar-refresh)
    ("q"   "Toggle Command Center" herdr-core-toggle)]
   ["Artifacts & More"
    ("p" "Terminal Artifacts"     herdr-core-agy-browse-focused-terminal)
    ("a" "Project Artifacts"      herdr-core-sidebar-browse-artifacts)
    ("A" "All Artifacts"          herdr-core-agy-browse-all)
    ("u" "Browse Rules"           herdr-core-agy-browse-rules)
    ("O" "Polish Report"          herdr-core-polish-open-report
     :if (lambda () (fboundp 'herdr-core-polish-open-report)))
    ("H" "Main Herdr Core Menu"   herdr-core-transient)]])

(defun herdr-core-sidebar-browse-artifacts ()
  "Open `*herdr-core-artifacts*' scoped to the terminal or project under point."
  (interactive)
  (let* ((addr (get-text-property (point) 'herdr-core-address))
         (proj (get-text-property (point) 'herdr-core-project))
         (term (cond
                (addr (or (seq-find (lambda (it)
                                      (string= (cdr (assoc 'address it)) addr))
                                    herdr-core--terminals-cache)
                          (herdr-core-terminal-get addr)))
                (proj (seq-find (lambda (it)
                                  (string= (herdr-core--terminal-project it) proj))
                                herdr-core--terminals-cache))))
         (backend (herdr-core--get-backend))
         (sid-fn (and backend (herdr-core-backend-get-session-id backend)))
         (sid (and term sid-fn (funcall sid-fn term)))
         (cwd (and term (herdr-core--terminal-cwd term))))
    (cond
     ((and addr sid (fboundp 'herdr-core-agy-artifacts-panel))
      (herdr-core-agy-artifacts-panel 'terminal sid cwd))
     ((and cwd (fboundp 'herdr-core-agy-artifacts-panel))
      (herdr-core-agy-artifacts-panel 'project sid cwd))
     ((fboundp 'herdr-core-agy-browse-all)
      (herdr-core-agy-browse-all))
     (t (user-error "Artifacts browser not available")))))

(defun herdr-core-sidebar-visit ()
  "Attach the `hc' terminal at point in the sidebar and focus its terminal window."
  (interactive)
  (let ((addr (get-text-property (point) 'herdr-core-address)))
    (if addr
        (herdr-core-attach addr nil nil)
      (user-error "Move point to a terminal line to attach"))))

(defun herdr-core-sidebar-preview ()
  "Display the `hc' terminal at point while keeping sidebar focus."
  (interactive)
  (let ((addr (get-text-property (point) 'herdr-core-address)))
    (if addr
        (herdr-core-attach addr nil t)
      (user-error "Move point to a terminal line to preview"))))

(defun herdr-core-sidebar-mouse-visit (event)
  "Handle mouse click EVENT in `*herdr-core-sidebar*'."
  (interactive "e")
  (mouse-set-point event)
  (herdr-core-sidebar-visit))

(defun herdr-core-sidebar--entry-positions ()
  "Return ordered `(POS . ADDR)' list for terminal entries in sidebar."
  (let (entries)
    (save-excursion
      (goto-char (point-min))
      (while (not (eobp))
        (let ((addr (get-text-property (point) 'herdr-core-entry-head)))
          (when addr
            (push (cons (line-beginning-position) addr) entries)))
        (forward-line 1)))
    (nreverse entries)))

(defun herdr-core-sidebar--move-session (delta)
  "Move by DELTA (+1 or -1) terminal sessions in `*herdr-core-sidebar*'."
  (let* ((entries (herdr-core-sidebar--entry-positions))
         (count (length entries)))
    (when (> count 0)
      (let* ((curr-addr (get-text-property (point) 'herdr-core-address))
             (curr-idx (or (and curr-addr
                                (cl-position curr-addr entries
                                             :key #'cdr :test #'string=))
                           (and herdr-core--focused-terminal-id
                                (cl-position herdr-core--focused-terminal-id entries
                                             :key #'cdr :test #'string=))
                           (if (> delta 0) -1 0)))
             (next-idx (mod (+ curr-idx delta) count))
             (target (nth next-idx entries))
             (target-pos (car target))
             (target-addr (cdr target)))
        (goto-char target-pos)
        (when (and herdr-core-sidebar-auto-focus-on-nav target-addr)
          (herdr-core-attach target-addr nil t)
          (let ((win (get-buffer-window (current-buffer) t)))
            (when (and win (window-live-p win))
              (set-window-point win (point)))))
        target-addr))))

(defun herdr-core-sidebar-next-session ()
  "Move to the next terminal session in `*herdr-core-sidebar*' and focus it."
  (interactive)
  (herdr-core-sidebar--move-session 1))

(defun herdr-core-sidebar-prev-session ()
  "Move to the previous terminal session in `*herdr-core-sidebar*' and focus it."
  (interactive)
  (herdr-core-sidebar--move-session -1))

;;;###autoload
(defun herdr-core-focus-sidebar ()
  "Move keyboard focus to the `*herdr-core-sidebar*' window."
  (interactive)
  (let* ((frame (or (herdr-core-get-separate-frame) (selected-frame)))
         (win (or (get-buffer-window "*herdr-core-sidebar*" frame)
                  (with-selected-frame frame
                    (herdr-core--display-sidebar)))))
    (when (and win (window-live-p win))
      (select-frame-set-input-focus (window-frame win))
      (select-window win)
      (when herdr-core-sidebar-fit-on-focus
        (herdr-core-sidebar-fit-width win)))))

;;;###autoload
(defun herdr-core-toggle-sidebar-focus ()
  "Toggle focus between `*herdr-core-sidebar*' and the active terminal."
  (interactive)
  (if (eq major-mode 'herdr-core-sidebar-mode)
      (let* ((frame (or (herdr-core-get-separate-frame) (selected-frame)))
             (term-win (herdr-core--main-terminal-window frame)))
        (if (and term-win (window-live-p term-win))
            (select-window term-win)
          (herdr-core-sidebar-visit)))
    (herdr-core-focus-sidebar)))

;;;###autoload
(defun herdr-core-next-session ()
  "Cycle to the next `herdr-core' terminal session."
  (interactive)
  (let* ((terms (or herdr-core--terminals-cache (herdr-core-terminal-list)))
         (addrs (mapcar (lambda (it) (cdr (assoc 'address it))) terms))
         (count (length addrs)))
    (if (= count 0)
        (user-error "No live herdr-core terminals")
      (let* ((curr (herdr-core--get-active-terminal-id))
             (idx (or (and curr (cl-position curr addrs :test #'string=)) -1))
             (next-addr (nth (mod (1+ idx) count) addrs)))
        (herdr-core-attach next-addr)))))

;;;###autoload
(defun herdr-core-prev-session ()
  "Cycle to the previous `herdr-core' terminal session."
  (interactive)
  (let* ((terms (or herdr-core--terminals-cache (herdr-core-terminal-list)))
         (addrs (mapcar (lambda (it) (cdr (assoc 'address it))) terms))
         (count (length addrs)))
    (if (= count 0)
        (user-error "No live herdr-core terminals")
      (let* ((curr (herdr-core--get-active-terminal-id))
             (idx (or (and curr (cl-position curr addrs :test #'string=)) 0))
             (prev-addr (nth (mod (1- idx) count) addrs)))
        (herdr-core-attach prev-addr)))))

(defun herdr-core--terminal-display-info (term)
  "Return plist `(:display-name STR :session-title STR)' for TERM."
  (let* ((addr (cdr (assoc 'address term)))
         (name (cdr (assoc 'name term)))
         (role (herdr-core--terminal-label term 'role))
         (display-name (cond
                        (role (format "%s (%s)" role addr))
                        (name (format "%s (%s)" name addr))
                        (t (format "Terminal %s" addr))))
         (backend (herdr-core--get-backend))
         (title-fn (and backend (herdr-core-backend-get-session-title backend)))
         (session-title (when title-fn
                          (ignore-errors (funcall title-fn term)))))
    (list :display-name display-name
          :session-title (and session-title
                              (not (string-empty-p session-title))
                              session-title))))

(defun herdr-core--sidebar-title-face (focused status &optional inactive)
  "Return sidebar title face spec for FOCUSED, STATUS, and INACTIVE."
  (let ((working (string= status "working")))
    (cond
     ((and focused inactive)
      '(herdr-core-sidebar-active-terminal-face
        herdr-core-sidebar-inactive-terminal-face))
     (inactive 'herdr-core-sidebar-inactive-terminal-face)
     ((and focused working)
      '(herdr-core-sidebar-active-terminal-face
        herdr-core-sidebar-working-terminal-face))
     (working 'herdr-core-sidebar-working-terminal-face)
     (focused 'herdr-core-sidebar-active-terminal-face)
     (t 'herdr-core-sidebar-terminal-face))))

(defun herdr-core--render-sidebar-buffer (buf terms)
  "Render TERMS into sidebar buffer BUF."
  (with-current-buffer buf
    (let ((inhibit-read-only t)
          (saved-addr (or herdr-core--focused-terminal-id
                          (get-text-property (point) 'herdr-core-address)))
          (saved-line (line-number-at-pos)))
      (erase-buffer)
      (insert (propertize " Herdr Core\n\n"
                          'face '(:weight bold :height 1.4 :inherit font-lock-keyword-face)))
      (if (null terms)
          (insert (propertize "  (no live terminals)\n  Press [n] to create one.\n"
                              'face 'shadow))
        (let ((grouped (seq-group-by #'herdr-core--terminal-project terms)))
          (dolist (group grouped)
            (let ((proj (car group))
                  (proj-terms (cdr group)))
              (insert (propertize (format " 📂 %s\n" proj)
                                  'face '(:weight bold :inherit font-lock-type-face)
                                  'herdr-core-project proj))
              (dolist (t-item proj-terms)
                (let* ((addr (cdr (assoc 'address t-item)))
                       (full (herdr-core--merge-terminal-detail t-item))
                       (inactive (herdr-core--terminal-inactive-p full))
                       (status (herdr-core--effective-status full))
                       (fmt (if inactive
                                '("○" . shadow)
                              (herdr-core--format-status status)))
                       (icon (car fmt))
                       (face (cdr fmt))
                       (focused (and herdr-core--focused-terminal-id
                                     (string= addr herdr-core--focused-terminal-id)))
                       (info (herdr-core--terminal-display-info full))
                       (disp (plist-get info :display-name))
                       (topic (plist-get info :session-title))
                       (branch (and herdr-core-sidebar-show-branch
                                    (herdr-core--git-branch
                                     (herdr-core--terminal-cwd full))))
                       (line-start (point)))
                  (insert (format "  %s %s%s\n"
                                  (propertize icon 'face face)
                                  (if focused
                                      (propertize "• " 'face 'success 'herdr-core-focus-dot t)
                                    "")
                                  (propertize disp
                                              'face (herdr-core--sidebar-title-face
                                                     focused status inactive)
                                              'herdr-core-disp-label t)))
                  (put-text-property line-start (1- (point)) 'herdr-core-entry-head addr)
                  (when branch
                    (insert (propertize (format "     ⎇ %s\n" branch)
                                        'face 'font-lock-constant-face)))
                  (when topic
                    (insert (propertize (format "     %s\n" topic)
                                        'face 'font-lock-doc-face)))
                  (add-text-properties
                   line-start (point)
                   `(herdr-core-address ,addr
                     herdr-core-project ,proj
                     herdr-core-status ,status
                     herdr-core-inactive ,inactive
                     help-echo ,(format "RET / mouse-1: Focus %s%s%s | h: menu | k: kill inactive"
                                        addr
                                        (if branch (format " [%s]" branch) "")
                                        (if inactive " [inactive shell]" ""))))
                  ;; Exclude trailing newline so adjacent entries don't merge `mouse-face'.
                  (put-text-property line-start (1- (point)) 'mouse-face 'highlight)))
              (insert "\n")))))
      (goto-char (point-min))
      (let* ((entries (herdr-core-sidebar--entry-positions))
             (match (and saved-addr
                         (seq-find (lambda (cell) (string= (cdr cell) saved-addr))
                                   entries))))
        (if match
            (goto-char (car match))
          (forward-line (1- saved-line))))
      (let ((win (get-buffer-window buf t)))
        (when (and win (window-live-p win))
          (set-window-point win (point)))))))

(defun herdr-core--sidebar-longest-line-width (buf &optional win)
  "Return the display column width needed to show the longest line in BUF.
When WIN is a live window on a graphical display, pixel measurement via
`window-text-pixel-size' is also considered to account for wide glyphs
and scaled faces."
  (with-current-buffer buf
    (let ((max-cols 0))
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (let ((w (string-width (buffer-substring-no-properties
                                  (line-beginning-position)
                                  (line-end-position)))))
            (when (> w max-cols)
              (setq max-cols w)))
          (forward-line 1)))
      (when (and win (window-live-p win) (display-graphic-p (window-frame win)))
        (let* ((cw (frame-char-width (window-frame win)))
               (px (ignore-errors
                     (car (window-text-pixel-size win (point-min) (point-max) t)))))
          (when (and px cw (> cw 0))
            (setq max-cols (max max-cols (ceiling (/ (float px) cw)))))))
      max-cols)))

;;;###autoload
(defun herdr-core-sidebar-fit-width (&optional win)
  "Resize `*herdr-core-sidebar*' window WIN to fit its longest line."
  (interactive)
  (let* ((buf (get-buffer "*herdr-core-sidebar*"))
         (win (or win (and buf (get-buffer-window buf t)))))
    (when (and buf (buffer-live-p buf) win (window-live-p win))
      (let* ((content-width (+ (herdr-core--sidebar-longest-line-width buf win) 2))
             (min-w (max herdr-core-sidebar-min-width herdr-core-sidebar-width))
             (frame-cap (max min-w (/ (frame-width (window-frame win)) 2)))
             (max-w (if herdr-core-sidebar-max-width
                        (min herdr-core-sidebar-max-width frame-cap)
                      frame-cap))
             (target (max min-w (min max-w content-width))))
        (herdr-core-sidebar-reset-width target win)))))

(defun herdr-core--sidebar-on-selection-change (win)
  "Handle focus changes for sidebar window WIN."
  (when (and herdr-core-sidebar-fit-on-focus
             (window-live-p win)
             (eq win (selected-window)))
    (herdr-core-sidebar-fit-width win)))

;;;###autoload
(defun herdr-core-sidebar-reset-width (&optional width win)
  "Reset `*herdr-core-sidebar*' window width to WIDTH or default.
When WIN is non-nil, resize that specific window."
  (interactive)
  (let* ((target (max herdr-core-sidebar-min-width
                      (or width herdr-core-sidebar-width)))
         (buf (get-buffer "*herdr-core-sidebar*"))
         (win (or win (and buf (get-buffer-window buf t)))))
    (when (and win (window-live-p win))
      (with-current-buffer (window-buffer win)
        (setq-local window-size-fixed nil)
        (setq-local window-min-width herdr-core-sidebar-min-width))
      (let* ((herdr-core--enforcing-sidebar-width t)
             (delta (- target (window-width win)))
             (clamped (and (/= delta 0)
                           (window-resizable win delta t t))))
        (when (and clamped (/= clamped 0))
          (ignore-errors (window-resize win clamped t t))))
      (window-preserve-size win t t))))

(defun herdr-core--enforce-sidebar-width (&optional frame)
  "Ensure `*herdr-core-sidebar*' in FRAME meets minimum width."
  (unless herdr-core--enforcing-sidebar-width
    (let* ((herdr-core--enforcing-sidebar-width t)
           (buf (get-buffer "*herdr-core-sidebar*"))
           (win (and buf (get-buffer-window buf (or frame t)))))
      (when (and win (window-live-p win))
        (with-current-buffer buf
          (setq-local window-size-fixed nil)
          (setq-local window-min-width herdr-core-sidebar-min-width))
        (when (< (window-width win) herdr-core-sidebar-min-width)
          (herdr-core-sidebar-reset-width herdr-core-sidebar-width))))))

;;;###autoload
(defun herdr-core--sidebar-update-focus ()
  "Update focus dot and bold face in `*herdr-core-sidebar*'."
  (when-let* ((buf (get-buffer "*herdr-core-sidebar*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (save-excursion
          ;; Remove existing focus dots
          (goto-char (point-min))
          (while (not (eobp))
            (let ((dot-start (text-property-any (point) (point-max) 'herdr-core-focus-dot t)))
              (if (not dot-start)
                  (goto-char (point-max))
                (let ((dot-end (or (next-single-property-change dot-start 'herdr-core-focus-dot)
                                   (point-max))))
                  (delete-region dot-start dot-end)
                  (goto-char dot-start)))))
          ;; Update bold/default faces and insert dot on focused entry
          (goto-char (point-min))
          (while (not (eobp))
            (let ((addr (get-text-property (point) 'herdr-core-entry-head)))
              (when addr
                (let* ((line-end (line-end-position))
                       (disp-start (text-property-any (point) line-end 'herdr-core-disp-label t))
                       (disp-end (and disp-start
                                      (or (next-single-property-change disp-start 'herdr-core-disp-label nil line-end)
                                          line-end)))
                       (focused (and herdr-core--focused-terminal-id
                                     (string= addr herdr-core--focused-terminal-id)))
                       (status (get-text-property (point) 'herdr-core-status))
                       (inactive (get-text-property (point) 'herdr-core-inactive)))
                  (when disp-start
                    (put-text-property disp-start disp-end 'face
                                       (herdr-core--sidebar-title-face
                                        focused status inactive))
                    (when focused
                      (let ((props (text-properties-at disp-start)))
                        (goto-char disp-start)
                        (insert (apply #'propertize "• "
                                       'face 'success
                                       'herdr-core-focus-dot t
                                       (plist-put (plist-put (copy-sequence props) 'face 'success)
                                                  'herdr-core-disp-label nil)))))))))
            (forward-line 1)))))))

(defun herdr-core-sidebar-refresh (&optional force-fetch)
  "Refresh the `*herdr-core-sidebar*' buffer if it exists.
When FORCE-FETCH is non-nil (or called interactively), bypass the cache."
  (interactive "p")
  (let ((buf (get-buffer "*herdr-core-sidebar*")))
    (when (buffer-live-p buf)
      (let ((terms (if force-fetch
                       (herdr-core-terminal-list)
                     (or herdr-core--terminals-cache (herdr-core-terminal-list)))))
        (herdr-core--render-sidebar-buffer buf terms))
      (herdr-core--enforce-sidebar-width))))

(defun herdr-core--display-sidebar ()
  "Display `*herdr-core-sidebar*' in a left side window and return its window."
  (let ((buf (get-buffer-create "*herdr-core-sidebar*")))
    (with-current-buffer buf
      (unless (eq major-mode 'herdr-core-sidebar-mode)
        (herdr-core-sidebar-mode))
      (setq-local window-size-fixed nil)
      (setq-local window-min-width herdr-core-sidebar-min-width))
    (herdr-core--render-sidebar-buffer buf (herdr-core-terminal-list))
    (let ((win (display-buffer-in-side-window
                buf
                `((side . left)
                  (slot . 0)
                  (window-width . ,herdr-core-sidebar-width)
                  (preserve-size . (t . nil))
                  (window-parameters . ((no-delete-other-windows . t)))))))
      (when (window-live-p win)
        (herdr-core-sidebar-reset-width herdr-core-sidebar-width))
      win)))

;; --- Command Center Frame & Workspace Alignment ---

(defun herdr-core-get-separate-frame ()
  "Find an existing frame named \"Herdr Core Command Center\"."
  (seq-find (lambda (f)
              (string= (frame-parameter f 'name) "Herdr Core Command Center"))
            (frame-list)))

;;;###autoload
(defun herdr-core-align-workspace ()
  "Ensure a live `herdr-core' terminal exists for the current project."
  (interactive)
  (let* ((proj-root (herdr-core--project-root))
         (proj-name (herdr-core--project-name))
         (terms (herdr-core-terminal-list)))
    (if (not (and proj-root proj-name))
        (car (mapcar (lambda (it) (cdr (assoc 'address it))) terms))
      (let ((existing (seq-find (lambda (it)
                                  (string= (herdr-core--terminal-project it) proj-name))
                                terms)))
        (if existing
            (let ((addr (cdr (assoc 'address existing))))
              (setq herdr-core--focused-terminal-id addr)
              addr)
          (herdr-core--spawn-agent-terminal proj-name proj-root))))))

;;;###autoload
(defun herdr-core-toggle ()
  "Toggle the Herdr Core Command Center (Sidebar + Ghostel Terminal)."
  (interactive)
  (if herdr-core-use-separate-frame
      (let ((frame (herdr-core-get-separate-frame)))
        (if (and frame (frame-live-p frame))
            (progn
              (delete-frame frame)
              (unless (herdr-core--events-needed-p)
                (herdr-core-events-stop)))
          (herdr-core-events-start)
          (let* ((target-addr (or (herdr-core-align-workspace)
                                  (herdr-core--get-active-terminal-id)))
                 (new-frame (make-frame '((name . "Herdr Core Command Center")
                                          (title . "Herdr Core Command Center")
                                          (width . 140)
                                          (height . 45)
                                          (menu-bar-lines . nil)
                                          (tool-bar-lines . nil)))))
            (select-frame-set-input-focus new-frame)
            (delete-other-windows)
            (herdr-core--display-sidebar)
            (when target-addr
              (herdr-core-attach target-addr)))))
    (let ((sidebar-win (get-buffer-window "*herdr-core-sidebar*")))
      (if sidebar-win
          (progn
            (delete-window sidebar-win)
            (unless (herdr-core--events-needed-p)
              (herdr-core-events-stop)))
        (herdr-core-events-start)
        (let ((target-addr (or (herdr-core-align-workspace)
                               (herdr-core--get-active-terminal-id))))
          (herdr-core--display-sidebar)
          (when target-addr
            (herdr-core-attach target-addr)))))))

(defun herdr-core-on-tab-select (_tab _frame)
  "Hook called after a tab is selected to align `herdr-core' workspace."
  (when herdr-core-auto-align-on-tab-select
    (herdr-core-align-workspace)))

;;;###autoload
(defun herdr-core-select-space ()
  "Interactively select a project space in `herdr-core' and attach its terminal."
  (interactive)
  (let ((terms (herdr-core-terminal-list)))
    (if (not terms)
        (message "No active herdr-core terminals found.")
      (let* ((choices (mapcar (lambda (t-item)
                                (let ((addr (cdr (assoc 'address t-item)))
                                      (proj (herdr-core--terminal-project t-item)))
                                  (cons (format "%s (%s)" proj addr) addr)))
                              terms))
             (selected (completing-read "Select Herdr Core space: "
                                        (mapcar #'car choices) nil t)))
        (when (and selected (not (string-empty-p selected)))
          (herdr-core-attach (cdr (assoc selected choices))))))))

(defun herdr-core--default-create-cwd ()
  "Return the CWD of the space under point in the sidebar, or `~/'."
  (or (when (eq major-mode 'herdr-core-sidebar-mode)
        (let* ((addr (get-text-property (point) 'herdr-core-address))
               (proj (get-text-property (point) 'herdr-core-project))
               (term (cond
                      (addr (or (seq-find (lambda (it)
                                            (string= (cdr (assoc 'address it)) addr))
                                          herdr-core--terminals-cache)
                                (herdr-core-terminal-get addr)))
                      (proj (seq-find (lambda (it)
                                        (string= (herdr-core--terminal-project it) proj))
                                      herdr-core--terminals-cache)))))
          (and term (herdr-core--terminal-cwd term))))
      (expand-file-name "~/")))

;;;###autoload
(defun herdr-core-create-space (label cwd &optional agent-name)
  "Create a new `herdr-core' project terminal.
Uses LABEL, CWD, and optional AGENT-NAME."
  (interactive
   (let* ((cwd (read-directory-name "CWD: " (herdr-core--default-create-cwd)))
          (default-label (or (herdr-core--project-name cwd) "project"))
          (label (read-string "Project label: " default-label))
          (agent-name (read-string "Terminal name (optional): ")))
     (list label cwd agent-name)))
  (if (or (string-empty-p label) (not cwd))
      (user-error "Label and CWD are required")
    (let ((addr (herdr-core--spawn-agent-terminal label cwd nil agent-name)))
      (if (not addr)
          (error "Failed to spawn herdr-core terminal for %s" label)
        (herdr-core-attach addr)
        (message "Created and attached herdr-core terminal %s (%s)" addr label)))))

;;;###autoload
(defun herdr-core-focus-agent ()
  "Interactively select and focus an active `herdr-core' agent terminal."
  (interactive)
  (let ((terms (herdr-core-terminal-list)))
    (if (not terms)
        (message "No active herdr-core terminals found.")
      (let* ((choices
              (mapcar
               (lambda (t-item)
                 (let* ((addr (cdr (assoc 'address t-item)))
                        (full (or (herdr-core-terminal-get addr) t-item))
                        (proj (herdr-core--terminal-project full))
                        (status (herdr-core--effective-status full))
                        (fmt (herdr-core--format-status status))
                        (info (herdr-core--terminal-display-info full))
                        (disp (plist-get info :display-name))
                        (topic (plist-get info :session-title))
                        (focused (and herdr-core--focused-terminal-id
                                      (string= addr herdr-core--focused-terminal-id)))
                        (label-str (format "[%s] %s (%s %s)%s%s"
                                           proj disp (car fmt) status
                                           (if topic (format " — %s" topic) "")
                                           (if focused " <focused>" ""))))
                   (cons label-str addr)))
               terms))
             (selected (completing-read "Focus Herdr Core terminal: "
                                        (mapcar #'car choices) nil t)))
        (when (and selected (not (string-empty-p selected)))
          (let ((addr (cdr (assoc selected choices))))
            (unless (or (get-buffer-window "*herdr-core-sidebar*" t)
                        (herdr-core-get-separate-frame))
              (herdr-core-toggle))
            (let ((frame (herdr-core-get-separate-frame)))
              (when (and frame (frame-live-p frame))
                (select-frame-set-input-focus frame)
                (raise-frame frame)))
            (herdr-core-attach addr)))))))

;;;###autoload
(defun herdr-core-rename-focused-agent (role-name)
  "Set the `role' label on the focused `herdr-core' terminal to ROLE-NAME."
  (interactive
   (let ((tid (herdr-core--get-active-terminal-id)))
     (if (not tid)
         (user-error "No focused herdr-core terminal found")
       (list (read-string (format "Set role label for %s: " tid))))))
  (let ((tid (herdr-core--get-active-terminal-id)))
    (when tid
      (call-process herdr-core-executable nil nil nil
                    "label" tid
                    (if (string-empty-p role-name)
                        "role="
                      (format "role=%s" role-name)))
      (remhash tid herdr-core--terminal-details-cache)
      (when-let* ((buf (herdr-core--find-terminal-buffer tid)))
        (with-current-buffer buf
          (ignore-errors
            (rename-buffer (herdr-core--buffer-name (herdr-core-terminal-get tid)) t))))
      (herdr-core-terminal-list)
      (herdr-core-sidebar-refresh)
      (message "Updated role label on %s" tid))))

;; --- Floating Status Posframe ---

;;;###autoload
(defun herdr-core-status-posframe (&optional _event)
  "Show a floating posframe status panel of `herdr-core' projects."
  (interactive)
  (let* ((terms (herdr-core-terminal-list))
         (output-buffer (get-buffer-create " *herdr-core-status-temp*"))
         (counter 0)
         (index-map nil))
    (unwind-protect
        (with-current-buffer output-buffer
          (erase-buffer)
          (insert "\n")
          (insert (propertize "  Herdr Core Status (hc)\n"
                              'face '(:weight bold :inherit font-lock-keyword-face)))
          (insert (propertize "  ======================\n\n" 'face 'shadow))
          (if (not terms)
              (insert "  No active herdr-core terminals found.\n")
            (dolist (group (seq-group-by #'herdr-core--terminal-project terms))
              (let ((proj (car group))
                    (proj-terms (cdr group)))
                (insert (propertize (format "  📂 %s\n" proj)
                                    'face '(:weight bold :inherit font-lock-type-face)))
                (dolist (t-item proj-terms)
                  (setq counter (1+ counter))
                  (let* ((addr (cdr (assoc 'address t-item)))
                         (full (or (herdr-core-terminal-get addr) t-item))
                         (status (herdr-core--effective-status full))
                         (fmt (herdr-core--format-status status))
                         (info (herdr-core--terminal-display-info full))
                         (disp (plist-get info :display-name))
                         (topic (plist-get info :session-title))
                         (focused (and herdr-core--focused-terminal-id
                                       (string= addr herdr-core--focused-terminal-id))))
                    (when (<= counter 9)
                      (push (cons (+ ?0 counter) addr) index-map))
                    (insert (format "    %s • %s: [%s %s]"
                                    (propertize (format "[%d]" counter) 'face 'font-lock-keyword-face)
                                    (propertize disp 'face 'bold)
                                    (car fmt)
                                    (propertize status 'face (cdr fmt))))
                    (when topic
                      (insert (propertize (format " — %s" topic) 'face 'font-lock-doc-face)))
                    (if focused
                        (insert (propertize " <focused>\n" 'face '(:weight bold :inherit error)))
                      (insert "\n"))))
                (insert "\n"))))
          (let ((content (buffer-string)))
            (if (and (fboundp 'posframe-workable-p) (posframe-workable-p))
                (let ((target-addr nil))
                  (posframe-show
                   "herdr-core-status"
                   :border-width 1
                   :internal-border-width 10
                   :poshandler #'posframe-poshandler-frame-center
                   :string content)
                  (unwind-protect
                      (let ((key (read-key "Press [1-9] to attach terminal, or any key to dismiss...")))
                        (when (not (consp key))
                          (setq target-addr (cdr (assoc key index-map)))))
                    (posframe-delete "herdr-core-status"))
                  (when target-addr
                    (herdr-core-attach target-addr)))
              (with-output-to-temp-buffer "*Herdr Core Status*"
                (princ content)))))
      (when (buffer-live-p output-buffer)
        (kill-buffer output-buffer)))))

;; --- Multi-Line Prompt Buffer (*herdr-core-prompt*) ---

(defvar-local herdr-core--prompt-target-terminal nil
  "Target `hc' terminal address for `*herdr-core-prompt*'.")

(defvar-local herdr-core-prompt--history-index nil
  "Current history index in `*herdr-core-prompt*'.")

(defvar-local herdr-core-prompt--saved-draft ""
  "Saved unsent draft before history cycling in `*herdr-core-prompt*'.")

(defvar herdr-core-prompt-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'herdr-core-prompt-send)
    (define-key map (kbd "C-c C-k") #'herdr-core-prompt-kill)
    (define-key map (kbd "M-p") #'herdr-core-prompt-history-prev)
    (define-key map (kbd "M-n") #'herdr-core-prompt-history-next)
    map)
  "Keymap for `herdr-core-prompt-mode'.")

(define-minor-mode herdr-core-prompt-mode
  "Minor mode for composing multi-line prompts for `herdr-core' terminals."
  :lighter " HC-Prompt"
  :keymap herdr-core-prompt-mode-map)

(defun herdr-core-prompt--body-start ()
  "Return point where prompt body begins (after the HTML comment header)."
  (save-excursion
    (goto-char (point-min))
    (if (looking-at "^<!--.*-->\n*")
        (match-end 0)
      (point-min))))

(defun herdr-core-prompt--body-text ()
  "Return prompt body text without the HTML comment header."
  (buffer-substring-no-properties (herdr-core-prompt--body-start) (point-max)))

(defun herdr-core-prompt--draft-file (&optional terminal-id)
  "Return the draft file path for TERMINAL-ID (or the base draft file)."
  (when herdr-core-prompt-draft-file
    (if (and terminal-id (not (string-empty-p terminal-id)))
        (let ((base (file-name-sans-extension herdr-core-prompt-draft-file))
              (ext (file-name-extension herdr-core-prompt-draft-file)))
          (if ext
              (format "%s-%s.%s" base (herdr-core--sanitize-name terminal-id) ext)
            (format "%s-%s" base (herdr-core--sanitize-name terminal-id))))
      herdr-core-prompt-draft-file)))

(defun herdr-core-prompt--save-draft-hook (&rest _)
  "Auto-save the current `*herdr-core-prompt*' body to the per-terminal draft file."
  (when-let* ((draft-file (and herdr-core-prompt-mode
                               (herdr-core-prompt--draft-file
                                herdr-core--prompt-target-terminal))))
    (let ((body (string-trim (herdr-core-prompt--body-text))))
      (ignore-errors
        (if (string-empty-p body)
            (when (file-exists-p draft-file)
              (delete-file draft-file))
          (let ((inhibit-message t)
                (write-region-inhibit-fsync t))
            (write-region body nil draft-file nil 'silent)))))))

(defun herdr-core-prompt--load-draft (&optional terminal-id)
  "Read and return any saved prompt draft for TERMINAL-ID."
  (when-let* ((draft-file (herdr-core-prompt--draft-file terminal-id))
              (_ (file-readable-p draft-file)))
    (with-temp-buffer
      (insert-file-contents draft-file)
      (let ((text (string-trim (buffer-string))))
        (unless (string-empty-p text)
          text)))))

(defun herdr-core-prompt--clear-draft (&optional terminal-id)
  "Delete the saved draft file for TERMINAL-ID if it exists."
  (when-let* ((draft-file (herdr-core-prompt--draft-file terminal-id))
              (_ (file-exists-p draft-file)))
    (ignore-errors (delete-file draft-file))))

(defun herdr-core-prompt-history-prev ()
  "Cycle backward through `herdr-core-prompt-history'."
  (interactive)
  (if (null herdr-core-prompt-history)
      (user-error "No prompt history available")
    (let ((next-idx (if (null herdr-core-prompt--history-index)
                        0
                      (1+ herdr-core-prompt--history-index))))
      (if (>= next-idx (length herdr-core-prompt-history))
          (user-error "Beginning of prompt history")
        (when (null herdr-core-prompt--history-index)
          (setq herdr-core-prompt--saved-draft (herdr-core-prompt--body-text)))
        (setq herdr-core-prompt--history-index next-idx)
        (let ((start (herdr-core-prompt--body-start)))
          (delete-region start (point-max))
          (goto-char start)
          (insert (nth next-idx herdr-core-prompt-history)))))))

(defun herdr-core-prompt-history-next ()
  "Cycle forward through `herdr-core-prompt-history'."
  (interactive)
  (if (null herdr-core-prompt--history-index)
      (user-error "End of prompt history")
    (let ((next-idx (1- herdr-core-prompt--history-index))
          (start (herdr-core-prompt--body-start)))
      (delete-region start (point-max))
      (goto-char start)
      (if (< next-idx 0)
          (progn
            (setq herdr-core-prompt--history-index nil)
            (insert (or herdr-core-prompt--saved-draft "")))
        (setq herdr-core-prompt--history-index next-idx)
        (insert (nth next-idx herdr-core-prompt-history))))))

(defun herdr-core--extract-input-from-string (str)
  "Extract already-typed prompt input from terminal text STR, or nil if empty."
  (let* ((lines (split-string (or str "") "\n"))
         (rule-re "^[ \t]*─\\{10,\\}[ \t]*$")
         (rev (reverse lines))
         (bot-idx nil)
         (top-idx nil)
         (idx 0))
    ;; Locate the bottom-most `──── ... ────' prompt box
    (while (and rev (null top-idx))
      (when (string-match-p rule-re (car rev))
        (if (null bot-idx)
            (setq bot-idx idx)
          (setq top-idx idx)))
      (setq rev (cdr rev)
            idx (1+ idx)))
    (or
     (when (and bot-idx top-idx (> top-idx (1+ bot-idx)))
       (let* ((total (length lines))
              (start (- total top-idx))
              (end (- total bot-idx 1))
              (box-lines (cl-subseq lines start end))
              (joined (string-trim
                       (mapconcat
                        (lambda (l)
                          (let ((s (string-trim l)))
                            (if (string-match "^>[ \t]*\\(.*\\)$" s)
                                (match-string 1 s)
                              s)))
                        box-lines "\n"))))
         (when (and (not (string-empty-p joined))
                    (not (string-prefix-p "Type your message" joined)))
           joined)))
     ;; Fallback for standard shell prompts
     (let ((scan (reverse lines))
           (found nil))
       (while (and scan (not found))
         (let ((line (car scan)))
           (when (string-match "\\(?:❯\\|»\\|\\$\\|%\\|#\\|>\\)[ \t]*\\(.*\\)$" line)
             (let ((matched (string-trim (or (match-string 1 line) ""))))
               (when (and (not (string-empty-p matched))
                          (not (string-prefix-p "Type your message" matched)))
                 (setq found matched)))))
         (setq scan (cdr scan)))
       found))))

(defun herdr-core--extract-terminal-input (terminal-id)
  "Read the visible prompt area of TERMINAL-ID and return any typed input, or nil."
  (when (and terminal-id (not (string-empty-p terminal-id)))
    (with-temp-buffer
      (when (zerop (call-process herdr-core-executable nil t nil
                                 "read" "--lines" "15" terminal-id))
        (herdr-core--extract-input-from-string (buffer-string))))))

(defun herdr-core--clear-terminal-input (terminal-id)
  "Clear any unfinished input in TERMINAL-ID's prompt line."
  (when-let* ((buf (herdr-core--find-terminal-buffer terminal-id)))
    (when (fboundp 'ghostel-send-string)
      (with-current-buffer buf
        ;; C-e (end of line) + C-u (kill line backward)
        (ghostel-send-string "\x05\x15")))))

;;;###autoload
(defun herdr-core-prompt-open ()
  "Open `*herdr-core-prompt*' to compose a multi-line prompt for a `hc' terminal."
  (interactive)
  (let ((tid (herdr-core--prompt-target-terminal "Prompt target terminal")))
    (if (not tid)
        (user-error "No active herdr-core terminal found")
      (let* ((cached (seq-find (lambda (it)
                                 (string= (cdr (assoc 'address it)) tid))
                               herdr-core--terminals-cache))
             (term (or (and cached (assoc 'labels cached) cached)
                       (herdr-core-terminal-get tid)
                       cached))
             (disp (or (and term
                            (plist-get (herdr-core--terminal-display-info term) :display-name))
                       tid))
             (term-input (herdr-core--extract-terminal-input tid))
             (initial-text (or term-input
                               (herdr-core-prompt--load-draft tid)))
             (target-win (if (eq major-mode 'herdr-core-sidebar-mode)
                             (herdr-core--main-terminal-window)
                           (selected-window)))
             (buf (get-buffer-create "*herdr-core-prompt*"))
             (existing-win (get-buffer-window buf))
             (same-target (and (window-live-p existing-win)
                               (equal (buffer-local-value
                                       'herdr-core--prompt-target-terminal buf)
                                      tid))))
        (if same-target
            (select-window existing-win)
          (when term-input
            (herdr-core--clear-terminal-input tid))
          (with-current-buffer buf
            (remove-hook 'after-change-functions #'herdr-core-prompt--save-draft-hook t)
            (erase-buffer)
            (if (fboundp 'markdown-mode)
                (markdown-mode)
              (text-mode))
            (herdr-core-prompt-mode 1)
            (visual-line-mode 1)
            (setq-local herdr-core--prompt-target-terminal tid)
            (setq-local herdr-core-prompt--history-index nil)
            (setq-local herdr-core-prompt--saved-draft "")
            (insert (format "<!-- Target: %s. C-c C-c to send, C-c C-k to cancel, M-p/M-n for history. -->\n\n" disp))
            (when initial-text
              (insert initial-text)
              (goto-char (point-max)))
            (add-hook 'after-change-functions #'herdr-core-prompt--save-draft-hook nil t))
          (if (window-live-p existing-win)
              (progn
                (select-window existing-win)
                (switch-to-buffer buf))
            (let ((window (or (ignore-errors (split-window target-win -15 'below))
                              (ignore-errors (split-window target-win nil 'below)))))
              (if (window-live-p window)
                  (progn
                    (select-window window)
                    (switch-to-buffer buf))
                (pop-to-buffer buf)))))))))

(defun herdr-core-prompt-send ()
  "Submit the prompt in `*herdr-core-prompt*' to its target `hc' terminal."
  (interactive)
  (let ((tid herdr-core--prompt-target-terminal)
        (text (string-trim (herdr-core-prompt--body-text))))
    (if (not tid)
        (error "No target herdr-core terminal set")
      (when (string-empty-p text)
        (user-error "Prompt is empty"))
      (add-to-history 'herdr-core-prompt-history text)
      (herdr-core-prompt--clear-draft tid)
      (herdr-core-prompt-kill)
      (herdr-core--send-async
       tid text
       (lambda () (message "Sent prompt to hc terminal %s." tid)))
      (message "Sending prompt to hc terminal %s..." tid))))

(defun herdr-core-prompt-kill ()
  "Close `*herdr-core-prompt*'."
  (interactive)
  (let ((buf (get-buffer "*herdr-core-prompt*"))
        (win (get-buffer-window "*herdr-core-prompt*")))
    (when win (delete-window win))
    (when buf (kill-buffer buf))))

;; --- Quick Minibuffer Prompts & Dual-Agent Review ---

;;;###autoload
(defun herdr-core-quick-prompt (prompt)
  "Send PROMPT from the minibuffer to the active `herdr-core' terminal."
  (interactive (list (read-string "HC Agent prompt: " nil 'herdr-core-prompt-history)))
  (if (string-empty-p prompt)
      (user-error "Prompt cannot be empty")
    (let ((tid (herdr-core--prompt-target-terminal "Send prompt to")))
      (if (not tid)
          (user-error "No active herdr-core terminal found")
        (add-to-history 'herdr-core-prompt-history prompt)
        (if (herdr-core--send-to-terminal tid prompt t)
            (message "Sent prompt to hc terminal %s: %s" tid prompt)
          (error "Failed to send prompt to hc terminal %s" tid))))))

;;;###autoload
(defun herdr-core-query-at-point (query)
  "Send QUERY with current file and line context to a `herdr-core' terminal."
  (interactive (list (read-string "Question about code at point: " nil 'herdr-core-prompt-history)))
  (if (string-empty-p query)
      (user-error "Query cannot be empty")
    (let ((tid (herdr-core--prompt-target-terminal "Send query to")))
      (if (not tid)
          (user-error "No active herdr-core terminal found")
        (add-to-history 'herdr-core-prompt-history query)
        (when (and (buffer-file-name) (buffer-modified-p))
          (save-buffer))
        (let* ((file-path (buffer-file-name))
               (proj-root (herdr-core--project-root))
               (display-path (if (and file-path proj-root (string-prefix-p proj-root file-path))
                                 (file-relative-name file-path proj-root)
                               (or file-path (buffer-name))))
               (line-context (if (use-region-p)
                                 (let ((s (line-number-at-pos (region-beginning)))
                                       (e (line-number-at-pos (region-end))))
                                   (if (= s e) (format "on line %d" s) (format "on lines %d-%d" s e)))
                               (format "on line %d" (line-number-at-pos))))
               (func-name (progn (require 'which-func nil t)
                                 (and (fboundp 'which-function) (which-function))))
               (formatted (format "In `%s` %s%s: %s"
                                  display-path line-context
                                  (if func-name (format " (inside `%s`)" func-name) "")
                                  query)))
          (if (herdr-core--send-to-terminal tid formatted t)
              (message "Sent query to hc terminal %s: %s" tid formatted)
            (error "Failed to send query to hc terminal %s" tid)))))))

(defvar herdr-core--review-target-alist nil
  "Alist mapping source terminal IDs to their last-used reviewer terminal ID.")

(defvar herdr-core--git-branch-cache (make-hash-table :test #'equal)
  "Cache mapping directory path -> `(TIMESTAMP . BRANCH)' for 5 seconds.")

(defun herdr-core--read-git-head (dir)
  "Read the Git branch name for DIR from `.git/HEAD' without spawning git.
Handles standard repos and Git worktrees (`.git' file with `gitdir:')."
  (when-let* ((root (locate-dominating-file dir ".git"))
              (dot-git (expand-file-name ".git" root))
              (git-dir
               (cond
                ((file-directory-p dot-git) dot-git)
                ((file-readable-p dot-git)
                 (with-temp-buffer
                   (insert-file-contents dot-git nil 0 512)
                   (when (re-search-forward "^gitdir:[ \t]*\\(.+\\)$" nil t)
                     (let ((target (string-trim (match-string 1))))
                       (if (file-name-absolute-p target)
                           target
                         (expand-file-name target root))))))))
              (head-file (expand-file-name "HEAD" git-dir))
              (_ (file-readable-p head-file)))
    (with-temp-buffer
      (insert-file-contents head-file nil 0 256)
      (goto-char (point-min))
      (when (looking-at "^ref:[ \t]*refs/heads/\\(.+\\)$")
        (let ((br (string-trim (match-string 1))))
          (and (not (string-empty-p br)) br))))))

(defun herdr-core--git-branch (dir)
  "Return the current Git branch name in DIR, or nil."
  (when (and dir (file-directory-p dir))
    (let* ((norm (directory-file-name (expand-file-name dir)))
           (cached (gethash norm herdr-core--git-branch-cache))
           (now (float-time)))
      (if (and cached (< (- now (car cached)) 5.0))
          (cdr cached)
        (let ((branch (ignore-errors (herdr-core--read-git-head dir))))
          (puthash norm (cons now branch) herdr-core--git-branch-cache)
          branch)))))

(defun herdr-core--review-terminal-name (proj-name source-term branch)
  "Return `(ROLE . NAME)' for a newly spawned reviewer terminal."
  (let* ((src-label (and source-term
                         (or (herdr-core--terminal-label source-term 'role)
                             (cdr (assoc 'name source-term)))))
         (topic (cond
                 ((and branch (not (member branch '("main" "master")))) branch)
                 ((and src-label (not (string-empty-p src-label))) src-label)
                 (t proj-name)))
         (role (format "review: %s" topic))
         (name (herdr-core--sanitize-name (format "rev-%s" topic))))
    (cons role name)))

(defun herdr-core--select-terminal-target (prompt &optional exclude-id include-new-label default-id)
  "Prompt user with PROMPT to pick a live `hc' terminal.
Excludes EXCLUDE-ID if non-nil.  When INCLUDE-NEW-LABEL is non-nil, includes it
as an option and returns `'new' if selected.  If DEFAULT-ID matches a live
terminal, it is used as the default; otherwise INCLUDE-NEW-LABEL is default."
  (let* ((terms (seq-filter (lambda (it)
                              (not (and exclude-id
                                        (string= (cdr (assoc 'address it)) exclude-id))))
                            (herdr-core-terminal-list)))
         (choices
          (mapcar
           (lambda (t-item)
             (let* ((addr (cdr (assoc 'address t-item)))
                    (full (or (and (null (assoc 'labels t-item))
                                   (herdr-core-terminal-get addr))
                              t-item))
                    (proj (herdr-core--terminal-project full))
                    (info (herdr-core--terminal-display-info full))
                    (disp (plist-get info :display-name)))
               (cons (format "[%s] %s" proj disp) addr)))
           terms))
         (default-entry (and default-id
                             (seq-find (lambda (c) (string= (cdr c) default-id)) choices)))
         (all-choices (if include-new-label
                          (if default-entry
                              (cons default-entry
                                    (cons (cons include-new-label 'new)
                                          (remove default-entry choices)))
                            (cons (cons include-new-label 'new) choices))
                        choices))
         (default-label (or (car default-entry) include-new-label (caar all-choices))))
    (unless all-choices
      (user-error "No live herdr-core terminals available"))
    (let ((selected (completing-read
                     (if default-label (format "%s (default %s): " prompt default-label) (concat prompt ": "))
                     (mapcar #'car all-choices)
                     nil t nil nil default-label)))
      (cdr (assoc selected all-choices)))))

(defun herdr-core--build-review-prompt (scope cwd &optional custom-notes)
  "Build a git-scoped code review prompt for SCOPE in CWD.
Includes optional CUSTOM-NOTES when non-empty."
  (let* ((scope-desc
          (pcase scope
            ('uncommitted
             (format "Please review all uncommitted changes (`git status` and `git diff` / staged changes) in `%s`." cwd))
            ('branch
             (format "Please review all commits and changes on the current branch compared to `main` (or `master`) in `%s` (e.g. `git diff main...HEAD`)." cwd))
            ('head
             (format "Please review the most recent commit (`git show HEAD`) in `%s`." cwd))
            (_
             (format "Please inspect the workspace `%s` and conduct a thorough code review." cwd))))
         (notes (if (and (stringp custom-notes) (not (string-empty-p (string-trim custom-notes))))
                    (format "\n\nAdditional focus/notes:\n> %s" (string-trim custom-notes))
                  "")))
    (format "%s\n\nFocus on correctness, edge cases, security, and maintainability. Report concrete findings with file paths and line numbers.%s"
            scope-desc notes)))

(defun herdr-core--send-when-ready (terminal-id text)
  "Wait asynchronously for TERMINAL-ID to become ready, then send TEXT."
  (make-process
   :name (format "hc-wait-%s" terminal-id)
   :buffer nil
   :command (list herdr-core-executable "wait" "--timeout" "20" terminal-id)
   :noquery t
   :sentinel (lambda (p _event)
               (when (eq (process-status p) 'exit)
                 (let ((code (process-exit-status p)))
                   (if (zerop code)
                       (if (herdr-core--send-to-terminal terminal-id text t)
                           (message "Sent prompt to %s." terminal-id)
                         (message "herdr-core: failed to send prompt to %s" terminal-id))
                     (message "herdr-core: `hc wait' failed for %s (exit %d); prompt not sent"
                              terminal-id code)))))))

(defun herdr-core--dispatch-to-terminal (tid is-new-p prompt &optional label)
  "Send PROMPT to TID, waiting for startup readiness when IS-NEW-P is non-nil.
LABEL is an optional short description for user messages."
  (let ((desc (or label "prompt")))
    (if is-new-p
        (progn
          (herdr-core--send-when-ready tid prompt)
          (message "Spawning %s; will send %s when ready..." tid desc))
      (if (herdr-core--send-to-terminal tid prompt t)
          (progn
            (herdr-core-sidebar-refresh)
            (message "Sent %s to %s." desc tid))
        (error "Failed to send %s to %s" desc tid)))))

;;;###autoload
(defun herdr-core-review-changes ()
  "Send a git-scoped code review request to a `hc' terminal.
If the current terminal previously triggered a review and that reviewer
terminal is still live, it is offered as the default; otherwise
`[New Reviewer]' is default."
  (interactive)
  (let* ((source-tid (herdr-core--get-active-terminal-id))
         (source-term (and source-tid (or (herdr-core-terminal-get source-tid)
                                          `((address . ,source-tid)))))
         (cwd (or (and source-term (herdr-core--terminal-cwd source-term))
                  (herdr-core--project-root)
                  default-directory))
         (proj-name (or (and source-term (herdr-core--terminal-project source-term))
                        (herdr-core--project-name cwd)
                        "project"))
         (prev-rev (and source-tid (cdr (assoc source-tid herdr-core--review-target-alist))))
         (target (herdr-core--select-terminal-target
                  "Review target" source-tid "[New Reviewer]" prev-rev))
         (scope-choice (completing-read
                        "Review scope: "
                        '("Uncommitted changes (git diff)"
                          "Branch diff (vs main)"
                          "Last commit (HEAD)"
                          "General workspace review")
                        nil t nil nil "Uncommitted changes (git diff)"))
         (scope (cond
                 ((string-prefix-p "Uncommitted" scope-choice) 'uncommitted)
                 ((string-prefix-p "Branch" scope-choice) 'branch)
                 ((string-prefix-p "Last commit" scope-choice) 'head)
                 (t 'custom)))
         (notes (read-string "Optional review notes: "))
         (rev-id (if (eq target 'new)
                     (pcase-let* ((branch (herdr-core--git-branch cwd))
                                  (`(,role . ,name) (herdr-core--review-terminal-name
                                                     proj-name source-term branch))
                                  (addr (herdr-core--spawn-agent-terminal
                                         proj-name cwd role name t)))
                       (unless addr
                         (error "Failed to spawn reviewer terminal"))
                       addr)
                   target))
         (prompt (herdr-core--build-review-prompt scope cwd notes)))
    (when source-tid
      (setf (alist-get source-tid herdr-core--review-target-alist nil nil #'string=) rev-id))
    (herdr-core--dispatch-to-terminal rev-id (eq target 'new) prompt
                                      (format "%s review request" scope))))

(defun herdr-core--extract-terminal-response (terminal-id)
  "Extract the latest response from TERMINAL-ID."
  (let* ((backend (herdr-core--get-backend))
         (extract-fn (and backend (herdr-core-backend-extract-output backend)))
         (extracted (and extract-fn (funcall extract-fn terminal-id nil 100))))
    (if (and extracted (not (string-empty-p (string-trim extracted))))
        (string-trim extracted)
      (with-temp-buffer
        (when (zerop (call-process herdr-core-executable nil t nil
                                   "read" "--lines" "100" terminal-id))
          (let* ((raw (buffer-string))
                 (prune-fn (and backend (herdr-core-backend-import-output backend))))
            (string-trim (if prune-fn (funcall prune-fn raw) raw))))))))

;;;###autoload
(defun herdr-core-handoff-to-terminal ()
  "Send region or active terminal's latest response to another `hc' terminal."
  (interactive)
  (let* ((from-region-p (use-region-p))
         (source-tid (unless from-region-p (herdr-core--get-active-terminal-id)))
         (context (cond
                   (from-region-p
                    (buffer-substring-no-properties (region-beginning) (region-end)))
                   (source-tid
                    (herdr-core--extract-terminal-response source-tid))
                   (t nil))))
    (when (or (null context) (string-empty-p (string-trim context)))
      (user-error "No active region or terminal response to hand off"))
    (let* ((preview (truncate-string-to-width
                     (replace-regexp-in-string "[ \t\n\r]+" " " (string-trim context))
                     50 nil nil "…"))
           (target (herdr-core--select-terminal-target
                    (format "Handoff (\"%s\") to" preview) source-tid))
           (notes (read-string "Optional instruction for target terminal: "))
           (prompt (if (string-empty-p (string-trim notes))
                       context
                     (format "%s\n\n---\n\n%s" (string-trim notes) context))))
      (if (herdr-core--send-to-terminal target prompt t)
          (message "Sent handoff to %s." target)
        (error "Failed to send handoff to %s" target)))))

;; --- Real-Time Push Event Stream (`hc events --json`) & Tab-Bar Indicator ---

(defvar herdr-core-tab-bar-indicator-mode nil)

(defvar herdr-core-tab-bar-string ""
  "Tab-bar indicator string for `herdr-core-tab-bar-indicator-mode'.")

(defun herdr-core--events-needed-p ()
  "Return non-nil if the `hc events --json' stream should stay active."
  (or herdr-core-tab-bar-indicator-mode
      (and (get-buffer-window "*herdr-core-sidebar*" t) t)
      (when-let* ((frame (herdr-core-get-separate-frame)))
        (frame-live-p frame))))

(defun herdr-core--format-tab-bar-from-terminals (terms)
  "Compute `herdr-core-tab-bar-string' from live TERMS list."
  (let ((working 0)
        (blocked 0)
        (done 0)
        (idle 0)
        (focused-proj nil))
    (dolist (t-item terms)
      (let ((addr (cdr (assoc 'address t-item)))
            (st (herdr-core--effective-status t-item)))
        (when (and herdr-core--focused-terminal-id
                   (string= addr herdr-core--focused-terminal-id))
          (setq focused-proj (herdr-core--terminal-project t-item)))
        (cond
         ((string= st "working") (setq working (1+ working)))
         ((member st '("blocked" "error")) (setq blocked (1+ blocked)))
         ((string= st "done")    (setq done (1+ done)))
         (t                      (setq idle (1+ idle))))))
    (when (and (null focused-proj) terms)
      (setq focused-proj (herdr-core--terminal-project (car terms))))
    (setq herdr-core-tab-bar-string
          (concat
           " [HC: "
           (propertize (concat "📂 " (or focused-proj "none")) 'face 'bold)
           " | "
           (propertize (concat "🏃 " (number-to-string working)) 'face 'warning)
           (if (> blocked 0)
               (concat " " (propertize (concat "🛑 " (number-to-string blocked)) 'face 'error))
             "")
           (if (> done 0)
               (concat " " (propertize (concat "✨ " (number-to-string done)) 'face 'font-lock-constant-face))
             "")
           " "
           (propertize (concat "💤 " (number-to-string idle)) 'face 'success)
           "] "))
    (force-mode-line-update t)))

(defun herdr-core--apply-events-refresh (terms)
  "Apply fetched live TERMS to tab-bar, sidebar, and session cache."
  (herdr-core--format-tab-bar-from-terminals terms)
  (herdr-core-sidebar-refresh)
  (herdr-core--persist-sessions terms))

(defun herdr-core--flush-events-refresh ()
  "Fetch live terminals asynchronously and update tab-bar, sidebar, and sessions."
  (setq herdr-core--events-refresh-timer nil)
  (if herdr-core--events-refresh-inflight
      (setq herdr-core--events-refresh-pending t)
    (setq herdr-core--events-refresh-inflight t)
    (herdr-core-terminal-list-async
     (lambda (terms)
       (setq herdr-core--events-refresh-inflight nil)
       (when terms
         (herdr-core--apply-events-refresh terms))
       (when herdr-core--events-refresh-pending
         (setq herdr-core--events-refresh-pending nil)
         (herdr-core--schedule-events-refresh))))))

(defun herdr-core--schedule-events-refresh ()
  "Debounce `hc events --json' refreshes across rapid event bursts."
  (when (timerp herdr-core--events-refresh-timer)
    (cancel-timer herdr-core--events-refresh-timer))
  (setq herdr-core--events-refresh-timer
        (run-at-time 0.25 nil #'herdr-core--flush-events-refresh)))

(defun herdr-core--handle-event-json (event-alist)
  "Process a single parsed JSON line EVENT-ALIST from `hc events --json'."
  (when event-alist
    (herdr-core--schedule-events-refresh)))

(defun herdr-core--events-filter (_proc chunk)
  "Process filter for `herdr-core--events-process' receiving CHUNK."
  (setq herdr-core--events-partial (concat herdr-core--events-partial chunk))
  (when (> (length herdr-core--events-partial) 1048576)
    (setq herdr-core--events-partial ""))
  (let ((lines (split-string herdr-core--events-partial "\n"))
        (last-event nil))
    (setq herdr-core--events-partial (car (last lines)))
    (dolist (line (butlast lines))
      (when (not (string-empty-p (string-trim line)))
        (let ((parsed (herdr-core--parse-json line)))
          (when parsed
            (setq last-event parsed)))))
    (when last-event
      (herdr-core--handle-event-json last-event))))

(defun herdr-core--events-sentinel (proc _event)
  "Handle `hc events --json' exit and reconnect if still enabled."
  (when (eq proc herdr-core--events-process)
    (setq herdr-core--events-process nil)
    (when (and (herdr-core--events-needed-p)
               (not (timerp herdr-core--events-reconnect-timer)))
      (setq herdr-core--events-reconnect-timer
            (run-at-time 2.0 nil
                         (lambda ()
                           (setq herdr-core--events-reconnect-timer nil)
                           (when (herdr-core--events-needed-p)
                             (herdr-core-events-start))))))))

;;;###autoload
(defun herdr-core-events-start ()
  "Start the persistent `hc events --json' push stream if not already running."
  (interactive)
  (when (timerp herdr-core--events-reconnect-timer)
    (cancel-timer herdr-core--events-reconnect-timer)
    (setq herdr-core--events-reconnect-timer nil))
  (unless (and herdr-core--events-process
               (process-live-p herdr-core--events-process))
    (when (file-executable-p herdr-core-executable)
      (setq herdr-core--events-partial "")
      (setq herdr-core--events-process
            (make-process
             :name "herdr-core-events"
             :buffer nil
             :command (list herdr-core-executable "events" "--json")
             :noquery t
             :filter #'herdr-core--events-filter
             :sentinel #'herdr-core--events-sentinel))
      (herdr-core--format-tab-bar-from-terminals (herdr-core-terminal-list)))))

;;;###autoload
(defun herdr-core-events-stop ()
  "Stop the persistent `hc events --json' push stream."
  (interactive)
  (when (timerp herdr-core--events-refresh-timer)
    (cancel-timer herdr-core--events-refresh-timer)
    (setq herdr-core--events-refresh-timer nil))
  (when (timerp herdr-core--events-reconnect-timer)
    (cancel-timer herdr-core--events-reconnect-timer)
    (setq herdr-core--events-reconnect-timer nil))
  (when (and herdr-core--events-process
             (process-live-p herdr-core--events-process))
    (delete-process herdr-core--events-process))
  (setq herdr-core--events-process nil))

(defun herdr-core-tab-bar-format-indicator ()
  "Format function for `tab-bar-format' when tab-bar indicator is active."
  (and herdr-core-tab-bar-indicator-mode
       `((herdr-core-status menu-item ,herdr-core-tab-bar-string herdr-core-status-posframe
                            :help "mouse-1: Open Herdr Core Status Panel"))))

;;;###autoload
(define-minor-mode herdr-core-tab-bar-indicator-mode
  "Toggle the event-driven `herdr-core' tab-bar status indicator."
  :global t
  :init-value nil
  :lighter nil
  (if herdr-core-tab-bar-indicator-mode
      (progn
        (herdr-core-events-start)
        (unless (member 'herdr-core-tab-bar-format-indicator tab-bar-format)
          (setq tab-bar-format (append tab-bar-format '(herdr-core-tab-bar-format-indicator)))
          (tab-bar-mode 1)))
    (setq tab-bar-format (delete 'herdr-core-tab-bar-format-indicator tab-bar-format))
    (unless (herdr-core--events-needed-p)
      (herdr-core-events-stop))))

;; --- Keymap, Minor Mode & Transient Menu ---

(defvar herdr-core-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c H t") #'herdr-core-toggle)
    (define-key map (kbd "C-c H a") #'herdr-core-align-workspace)
    (define-key map (kbd "C-c H s") #'herdr-core-send-region)
    (define-key map (kbd "C-c H p") #'herdr-core-paste)
    (define-key map (kbd "C-c H q") #'herdr-core-quick-prompt)
    (define-key map (kbd "C-c H ?") #'herdr-core-query-at-point)
    (define-key map (kbd "C-c H v") #'herdr-core-status-posframe)
    (define-key map (kbd "C-c H f") #'herdr-core-focus-agent)
    (define-key map (kbd "C-c H r") #'herdr-core-rename-focused-agent)
    (define-key map (kbd "C-c H w") #'herdr-core-review-changes)
    (define-key map (kbd "C-c H >") #'herdr-core-handoff-to-terminal)
    (define-key map (kbd "C-c H b") #'herdr-core-select-space)
    (define-key map (kbd "C-c H c") #'herdr-core-create-space)
    (define-key map (kbd "C-c H R") #'herdr-core-resurrect)
    (define-key map (kbd "C-c H i") #'herdr-core-agy-import-recent-output-to-buffer)
    (define-key map (kbd "C-c H I") #'herdr-core-agy-import-recent-output)
    (define-key map (kbd "H-M-c") #'herdr-core-toggle-sidebar-focus)
    map)
  "Keymap for `herdr-core-mode' (`C-c H' prefix).")

;;;###autoload
(define-minor-mode herdr-core-mode
  "Minor mode for interacting with `herdr-core' (`hc') native terminal workspaces."
  :init-value nil
  :lighter " HC"
  :keymap herdr-core-mode-map)

;;;###autoload
(define-globalized-minor-mode global-herdr-core-mode herdr-core-mode herdr-core-mode)

;;;###autoload
(transient-define-prefix herdr-core-transient ()
  "Transient prefix menu for Herdr Core (`hc') native Command Center."
  [:description
   (lambda ()
     (concat (propertize "Herdr Core (hc) Command Center" 'face 'transient-heading) "\n"))
   ["Command Center"
    ("v"   "Global Status Panel"   herdr-core-status-posframe)
    ("c"   "Toggle Command Center" herdr-core-toggle)
    ("R"   "Resurrect Sessions"    herdr-core-resurrect)]
   ["Terminals & Projects"
    ("n"   "New Project Terminal"  herdr-core-create-space)
    ("g"   "Open Multi-line Prompt" herdr-core-prompt-open)
    ("j"   "Jump/Focus Terminal"   herdr-core-focus-agent)
    ("l"   "Set Role Label"        herdr-core-rename-focused-agent)]
   ["Direct Prompting"
    ("q"   "Quick Minibuffer Prompt" herdr-core-quick-prompt)
    ("x"   "Query Code at Point"     herdr-core-query-at-point)]
   ["Review & Handoff"
    ("w"   "Review Git Changes"   herdr-core-review-changes)
    (">"   "Handoff to Terminal"  herdr-core-handoff-to-terminal)]
   ["Text & Pipeline"
    ("r"   "Send Region"          herdr-core-send-region)
    ("y"   "Paste Clipboard"      herdr-core-paste)
    ("i"   "Import to New Buffer" herdr-core-agy-import-recent-output-to-buffer)
    ("I"   "Import Recent Output" herdr-core-agy-import-recent-output)]
   ["Artifacts"
    ("p"   "Browse Terminal Artifacts" herdr-core-agy-browse-focused-terminal)
    ("a"   "Browse Project Artifacts"  herdr-core-agy-browse)
    ("A"   "Browse All Artifacts"      herdr-core-agy-browse-all)
    ("f"   "Search Artifacts (rg)"     herdr-core-agy-search-artifacts)
    ("u"   "Browse Rules (GEMINI/AGENTS)" herdr-core-agy-browse-rules)]])

(provide 'herdr-core)

(when (and (herdr-core-honoria-available-p)
           (locate-library "herdr-core-honoria"))
  (require 'herdr-core-honoria nil t))

;;; herdr-core.el ends here
