;;; herdr-core-honoria.el --- Honoria workflow integration for herdr-core-mode -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; Author: Bunny Lushington
;; Package-Requires: ((emacs "29.1"))

;;; Commentary:

;; Optional Emacs integration for `honoria herdr', streamlining GitHub issue
;; planning, PR code reviews, PR reviewer-note remediation, and future
;; Honoria-backed workflows using `honoria' worktrees and `herdr-core' (`hc')
;; `agy' sessions.
;;
;; This module is automatically loaded and exposed by `herdr-core' only when
;; the `honoria' CLI executable is available.  When `honoria' is not installed,
;; none of its keybindings or transient sections are exposed.

;;; Code:

(require 'cl-lib)
(require 'compile)
(require 'seq)
(require 'subr-x)
(require 'transient)
(require 'herdr-core)

(declare-function markdown-mode "markdown-mode" ())

(defgroup herdr-core-honoria nil
  "Honoria (`honoria herdr') workflow integration for `herdr-core-mode'."
  :group 'herdr-core)

(defun herdr-core-honoria--find-tool (name &rest extra-dirs)
  "Locate executable NAME in `exec-path' or EXTRA-DIRS."
  (or (executable-find name)
      (seq-find #'file-executable-p
                (mapcar (lambda (d) (expand-file-name name d)) extra-dirs))
      name))

(defcustom herdr-core-honoria-hc-executable
  (or (and (boundp 'herdr-core-executable) herdr-core-executable)
      (herdr-core-honoria--find-tool "hc" "~/.local/bin" "/opt/homebrew/bin"))
  "Path or name of the `hc' CLI executable passed via `HONORIA_HC_BIN'."
  :type '(choice (const nil) string)
  :group 'herdr-core-honoria)

(defcustom herdr-core-honoria-gh-executable
  (herdr-core-honoria--find-tool "gh" "/opt/homebrew/bin" "/usr/local/bin" "~/.local/bin")
  "Path or name of the `gh' CLI executable passed via `HONORIA_GH_BIN'."
  :type '(choice (const nil) string)
  :group 'herdr-core-honoria)

(defcustom herdr-core-honoria-repo-dir nil
  "Optional `HONORIA_REPO_DIR' override passed to `honoria herdr'.
When nil, inherits `HONORIA_REPO_DIR' from the environment (or
`honoria-repo-dir' if loaded)."
  :type '(choice (const :tag "Inherit environment" nil) directory)
  :group 'herdr-core-honoria)

(defcustom herdr-core-honoria-subcommand '("herdr")
  "Subcommand arguments prepended when invoking `honoria'."
  :type '(repeat string)
  :group 'herdr-core-honoria)

(defcustom herdr-core-honoria-polish-dir
  (expand-file-name
   "honoria/herdr/polish"
   (let ((xdg (getenv "XDG_CACHE_HOME")))
     (if (and xdg (not (string-empty-p xdg)))
         xdg
       (expand-file-name "~/.cache"))))
  "Directory where `honoria herdr polish' stores per-PR and per-stack reports."
  :type 'directory
  :group 'herdr-core-honoria)

(defvar herdr-core-honoria-keybindings
  '(("C-c H P" . herdr-core-plan-issue)
    ("C-c H W" . herdr-core-review-pr)
    ("C-c H F" . herdr-core-remedy-pr)
    ("C-c H L" . herdr-core-polish-pr)
    ("C-c H S" . herdr-core-polish-pr-stack)
    ("C-c H D" . herdr-core-deps-stack)
    ("C-c H O" . herdr-core-polish-open-report))
  "Keybindings registered into `herdr-core-mode-map' when `honoria' is available.")

(defvar herdr-core-honoria--transient-registered nil
  "Non-nil once the Honoria column has been registered on `herdr-core-transient'.")

(defun herdr-core-honoria--process-environment ()
  "Return `process-environment' with `PATH' and `HONORIA_*' tool overrides."
  (let* ((honoria-exe (herdr-core-honoria-resolve-executable))
         (extra (delq nil
                      (append
                       (mapcar #'expand-file-name herdr-core-honoria-extra-path)
                       (mapcar (lambda (exe)
                                 (when (and (stringp exe) (file-name-directory exe))
                                   (directory-file-name
                                    (file-name-directory (expand-file-name exe)))))
                               (list honoria-exe
                                     herdr-core-honoria-hc-executable
                                     herdr-core-honoria-gh-executable)))))
         (cur-path (or (getenv "PATH") ""))
         (new-path (string-join (delete-dups (append extra (split-string cur-path path-separator t)))
                                path-separator))
         (repo-dir (or herdr-core-honoria-repo-dir
                       (let ((env-dir (getenv "HONORIA_REPO_DIR")))
                         (and env-dir (not (string-empty-p env-dir)) env-dir))
                       (and (boundp 'honoria-repo-dir)
                            (stringp honoria-repo-dir)
                            (not (string-empty-p honoria-repo-dir))
                            honoria-repo-dir)
                       (let ((default-ws (expand-file-name "~/workspace")))
                         (and (file-directory-p (expand-file-name ".honoria" default-ws))
                              default-ws))))
         (env (copy-sequence process-environment)))
    (let ((process-environment env))
      (setenv "PATH" new-path)
      (when (and (stringp repo-dir) (not (string-empty-p repo-dir)))
        (setenv "HONORIA_REPO_DIR" (expand-file-name repo-dir)))
      (when (and (stringp herdr-core-honoria-hc-executable)
                 (not (string-empty-p herdr-core-honoria-hc-executable)))
        (setenv "HONORIA_HC_BIN"
                (if (file-name-directory herdr-core-honoria-hc-executable)
                    (expand-file-name herdr-core-honoria-hc-executable)
                  herdr-core-honoria-hc-executable)))
      (when (and (stringp herdr-core-honoria-gh-executable)
                 (not (string-empty-p herdr-core-honoria-gh-executable)))
        (setenv "HONORIA_GH_BIN"
                (if (file-name-directory herdr-core-honoria-gh-executable)
                    (expand-file-name herdr-core-honoria-gh-executable)
                  herdr-core-honoria-gh-executable)))
      process-environment)))

(defun herdr-core-honoria--ensure-executable ()
  "Return resolved `honoria' executable path or signal a `user-error'."
  (or (herdr-core-honoria-resolve-executable)
      (user-error "`honoria' executable not found")))

(defun herdr-core-honoria--build-args (args)
  "Construct full CLI argument list for `honoria herdr ARGS... --emacs'."
  (append herdr-core-honoria-subcommand args '("--emacs")))

(defun herdr-core-honoria--run-json (args)
  "Run `honoria herdr' with ARGS and `--emacs', returning parsed JSON."
  (let ((exe (herdr-core-honoria--ensure-executable))
        (process-environment (herdr-core-honoria--process-environment))
        (default-directory (or (herdr-core--project-root) default-directory)))
    (with-temp-buffer
      (let* ((full-args (herdr-core-honoria--build-args args))
             (exit-code (apply #'call-process exe nil t nil full-args)))
        (unless (zerop exit-code)
          (user-error "honoria %s failed (exit %d): %s"
                      (string-join (append herdr-core-honoria-subcommand args) " ")
                      exit-code
                      (string-trim (buffer-string))))
        (herdr-core--parse-json (buffer-string))))))

(defun herdr-core-honoria-list-workflows ()
  "Query supported workflows from `honoria herdr workflows --emacs'."
  (let ((raw (herdr-core-honoria--run-json '("workflows"))))
    (if (vectorp raw) (append raw nil) raw)))

(defun herdr-core-honoria--default-service (services)
  "Infer default service name from SERVICES vector/list using current directory."
  (let* ((dir (expand-file-name
               (or (when-let* ((tid (herdr-core--get-active-terminal-id))
                               (term (herdr-core-terminal-get tid)))
                     (herdr-core--terminal-cwd term))
                   (herdr-core--project-root)
                   default-directory)))
         (best-name nil)
         (best-len -1))
    (dolist (svc services)
      (when-let* ((path (cdr (assoc 'path svc)))
                  (expanded (file-name-as-directory (expand-file-name path))))
        (when (and (string-prefix-p expanded (file-name-as-directory dir))
                   (> (length expanded) best-len))
          (setq best-len (length expanded)
                best-name (cdr (assoc 'name svc))))))
    best-name))

(defun herdr-core-honoria--select-service ()
  "Prompt user to select a service from `honoria herdr services --emacs'."
  (let* ((raw (herdr-core-honoria--run-json '("services")))
         (services (if (vectorp raw) (append raw nil) raw))
         (names (mapcar (lambda (s) (cdr (assoc 'name s))) services)))
    (unless names
      (user-error "No services found via `honoria herdr services'"))
    (if (= (length names) 1)
        (car names)
      (let ((default (herdr-core-honoria--default-service services)))
        (completing-read
         (if default (format "Service (default %s): " default) "Service: ")
         names nil t nil nil default)))))

(defun herdr-core-honoria--format-issue-candidate (iss)
  "Format issue alist ISS as `(DISPLAY . NUMBER)'."
  (let* ((num (cdr (assoc 'number iss)))
         (title (or (cdr (assoc 'title iss)) ""))
         (labels-vec (cdr (assoc 'labels iss)))
         (labels (when labels-vec
                   (mapcar (lambda (l) (cdr (assoc 'name l)))
                           (if (vectorp labels-vec) (append labels-vec nil) labels-vec))))
         (label-str (if labels (format " [%s]" (string-join labels ", ")) "")))
    (cons (format "#%d %s%s" num title label-str) num)))

(defun herdr-core-honoria--format-pr-candidate (pr)
  "Format PR alist PR as `(DISPLAY . NUMBER)'."
  (let* ((num (cdr (assoc 'number pr)))
         (title (or (cdr (assoc 'title pr)) ""))
         (branch (or (cdr (assoc 'headRefName pr)) "")))
    (cons (format "#%d %s (%s)" num title branch) num)))

(defun herdr-core-honoria--select-issue (service)
  "Prompt user to select an open GitHub issue for SERVICE."
  (let* ((raw (herdr-core-honoria--run-json (list "list" "issues" "--service" service)))
         (issues (if (vectorp raw) (append raw nil) raw))
         (choices (mapcar #'herdr-core-honoria--format-issue-candidate issues)))
    (unless choices
      (user-error "No open issues found for %s" service))
    (let ((selected (completing-read (format "Issue (%s): " service)
                                     (mapcar #'car choices) nil t)))
      (cdr (assoc selected choices)))))

(defun herdr-core-honoria--select-pr (service prompt-prefix)
  "Prompt user to select an open GitHub PR for SERVICE using PROMPT-PREFIX."
  (let* ((raw (herdr-core-honoria--run-json (list "list" "prs" "--service" service)))
         (prs (if (vectorp raw) (append raw nil) raw))
         (choices (mapcar #'herdr-core-honoria--format-pr-candidate prs)))
    (unless choices
      (user-error "No open PRs found for %s" service))
    (let ((selected (completing-read (format "%s (%s): " prompt-prefix service)
                                     (mapcar #'car choices) nil t)))
      (cdr (assoc selected choices)))))

(defun herdr-core-honoria--dispatch (subcmd args &optional label)
  "Run `honoria herdr SUBCMD ARGS... --emacs' asynchronously and attach.
LABEL is an optional human-readable target description for status messages."
  (let* ((exe (herdr-core-honoria--ensure-executable))
         (process-environment (herdr-core-honoria--process-environment))
         (default-directory (or (herdr-core--project-root) default-directory))
         (full-args (herdr-core-honoria--build-args (cons subcmd args)))
         (desc (or label (string-join (cons subcmd args) " ")))
         (out-buf (generate-new-buffer (format " *honoria-herdr-%s*" subcmd))))
    (message "honoria herdr: running %s (%s)..." subcmd desc)
    (make-process
     :name (format "honoria-herdr-%s" subcmd)
     :buffer out-buf
     :command (cons exe full-args)
     :noquery t
     :sentinel
     (lambda (proc _event)
       (when (eq (process-status proc) 'exit)
         (let ((code (process-exit-status proc))
               (output (when (buffer-live-p out-buf)
                         (with-current-buffer out-buf (buffer-string)))))
           (when (buffer-live-p out-buf)
             (kill-buffer out-buf))
           (if (zerop code)
               (let* ((res (herdr-core--parse-json output))
                      (tid (cdr (assoc 'terminal res)))
                      (title (or (cdr (assoc 'title res)) ""))
                      (warning (cdr (assoc 'warning res))))
                 (herdr-core-terminal-list)
                 (herdr-core-sidebar-refresh t)
                 (when (and (stringp tid) (not (string-empty-p tid)))
                   (herdr-core-attach tid))
                 (if (and (stringp warning) (not (string-empty-p warning)))
                     (message "honoria herdr: %s (%s)" warning desc)
                   (message "honoria herdr: %s dispatched to %s (%s)"
                            desc (or tid "?") title)))
             (let* ((err-text (string-trim (or output "")))
                    (short-err (if (> (length err-text) 240)
                                   (concat (substring err-text 0 240) "…")
                                 err-text)))
               (message "honoria herdr %s failed (exit %d): %s"
                        subcmd code short-err)))))))))

(defun herdr-core-honoria--dispatch-numbered (subcmd service num &optional new-session-p extra-args)
  "Dispatch numbered workflow SUBCMD for SERVICE and NUM via `honoria herdr'."
  (let ((args (append (list service (number-to-string num))
                      (when new-session-p '("--new"))
                      extra-args)))
    (herdr-core-honoria--dispatch subcmd args (format "%s #%d" service num))))

(defun herdr-core-honoria--force-new-p (new-session-p)
  "Return non-nil if NEW-SESSION-P or transient `--new' option is active."
  (or new-session-p
      (and (fboundp 'transient-args)
           (member "--new" (transient-args 'herdr-core-transient)))))

(defun herdr-core-honoria--no-push-p (no-push-p)
  "Return non-nil if NO-PUSH-P or transient `--no-push' option is active."
  (or no-push-p
      (and (fboundp 'transient-args)
           (member "--no-push" (transient-args 'herdr-core-transient)))))

(defun herdr-core-honoria--deps-extra-args (no-merge-p)
  "Return CLI flags for `honoria herdr deps-stack' from NO-MERGE-P and transient."
  (let* ((targs (when (fboundp 'transient-args)
                  (transient-args 'herdr-core-transient)))
         (args nil))
    (when (or no-merge-p (member "--no-merge" targs))
      (push "--no-merge" args))
    (when (member "--include-major" targs)
      (push "--include-major" args))
    (nreverse args)))

;;;###autoload
(defun herdr-core-plan-issue (&optional new-session-p)
  "Select a GitHub issue and dispatch a planning session in a `honoria' worktree.
With prefix argument NEW-SESSION-P, always spawn a new `hc' terminal."
  (interactive "P")
  (herdr-core-honoria--ensure-executable)
  (let* ((service (herdr-core-honoria--select-service))
         (issue-num (herdr-core-honoria--select-issue service)))
    (herdr-core-honoria--dispatch-numbered
     "plan-issue" service issue-num
     (herdr-core-honoria--force-new-p new-session-p))))

;;;###autoload
(defun herdr-core-review-pr (&optional new-session-p)
  "Select a GitHub PR and dispatch a code review session in a `honoria' worktree.
With prefix argument NEW-SESSION-P, always spawn a new `hc' terminal."
  (interactive "P")
  (herdr-core-honoria--ensure-executable)
  (let* ((service (herdr-core-honoria--select-service))
         (pr-num (herdr-core-honoria--select-pr service "Review PR")))
    (herdr-core-honoria--dispatch-numbered
     "review-pr" service pr-num
     (herdr-core-honoria--force-new-p new-session-p))))

;;;###autoload
(defun herdr-core-remedy-pr (&optional new-session-p)
  "Select a GitHub PR, fetch reviewer notes, and dispatch a remediation session.
With prefix argument NEW-SESSION-P, always spawn a new `hc' terminal."
  (interactive "P")
  (herdr-core-honoria--ensure-executable)
  (let* ((service (herdr-core-honoria--select-service))
         (pr-num (herdr-core-honoria--select-pr service "Remedy PR")))
    (herdr-core-honoria--dispatch-numbered
     "remedy-pr" service pr-num
     (herdr-core-honoria--force-new-p new-session-p))))

;;;###autoload
(defun herdr-core-polish-pr (&optional no-push-p)
  "Select a GitHub PR and launch an automated `honoria herdr polish' loop in `hc'.
With prefix argument NO-PUSH-P (or transient `--no-push'), commit verified
fixes locally without pushing or updating GitHub PR comments."
  (interactive "P")
  (herdr-core-honoria--ensure-executable)
  (let* ((service (herdr-core-honoria--select-service))
         (pr-num (herdr-core-honoria--select-pr service "Polish PR"))
         (extra (when (herdr-core-honoria--no-push-p no-push-p) '("--no-push"))))
    (herdr-core-honoria--dispatch-numbered "polish" service pr-num nil extra)))

;;;###autoload
(defun herdr-core-polish-pr-stack (&optional no-push-p)
  "Select any PR in a stack and launch `honoria herdr polish-stack' in `hc'.
With prefix argument NO-PUSH-P (or transient `--no-push'), commit verified
fixes locally without pushing or updating GitHub PR comments."
  (interactive "P")
  (herdr-core-honoria--ensure-executable)
  (let* ((service (herdr-core-honoria--select-service))
         (pr-num (herdr-core-honoria--select-pr service "Polish PR stack"))
         (extra (when (herdr-core-honoria--no-push-p no-push-p) '("--no-push"))))
    (herdr-core-honoria--dispatch-numbered "polish-stack" service pr-num nil extra)))

;;;###autoload
(defun herdr-core-deps-stack (&optional no-merge-p)
  "Select a Honoria service and run `honoria herdr deps-stack' in `hc'.
Stacks eligible open Dependabot PRs locally (excluding major bumps unless
`--include-major' is enabled in transient), verifies the tail with auto-bisect,
approves passing PRs, and merges bottom-to-top.
With prefix argument NO-MERGE-P (or transient `--no-merge'), skips merging."
  (interactive "P")
  (herdr-core-honoria--ensure-executable)
  (let* ((service (herdr-core-honoria--select-service))
         (extra (herdr-core-honoria--deps-extra-args no-merge-p)))
    (herdr-core-honoria--dispatch
     "deps-stack" (cons service extra) (format "%s deps-stack" service))))

(defvar herdr-core-polish-report-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "q") #'quit-window)
    (define-key map (kbd "g") #'revert-buffer)
    map)
  "Keymap for `herdr-core-polish-report-mode'.")

(define-minor-mode herdr-core-polish-report-mode
  "Read-only, live-updating viewer for `honoria herdr polish' reports.
Enables `compilation-minor-mode' so `file:line' references jump straight
into the PR worktree, and `auto-revert-mode' to track live runs."
  :lighter " Polish-Report"
  :keymap herdr-core-polish-report-mode-map
  (when herdr-core-polish-report-mode
    (read-only-mode 1)
    (auto-revert-mode 1)
    (compilation-minor-mode 1)))

(defun herdr-core-honoria--extract-report-worktree (file)
  "Extract the `- **Worktree:** `PATH`' directory from polish report FILE."
  (when (and (stringp file) (file-readable-p file))
    (with-temp-buffer
      (insert-file-contents file nil 0 2048)
      (goto-char (point-min))
      (when (re-search-forward "^- \\*\\*Worktree:\\*\\* `\\([^`\n]+\\)`" nil t)
        (let ((dir (expand-file-name (match-string 1))))
          (when (file-directory-p dir)
            (file-name-as-directory dir)))))))

(defun herdr-core-honoria--terminal-report-path ()
  "Return the `report' label path for the active or sidebar-selected terminal."
  (let* ((addr (or (and (bound-and-true-p herdr-core--buffer-terminal-id)
                        herdr-core--buffer-terminal-id)
                   (when (eq major-mode 'herdr-core-sidebar-mode)
                     (get-text-property (point) 'herdr-core-address))))
         (term (when addr
                 (or (seq-find (lambda (it)
                                 (string= (cdr (assoc 'address it)) addr))
                               herdr-core--terminals-cache)
                     (herdr-core-terminal-get addr))))
         (path (and term (herdr-core--terminal-label term 'report))))
    (when (and (stringp path) (not (string-empty-p path)) (file-readable-p path))
      path)))

(defun herdr-core-honoria--list-polish-reports ()
  "Return newest-first `(DISPLAY . PATH)' alist of saved polish `report.md' files."
  (let ((root (expand-file-name herdr-core-honoria-polish-dir))
        (entries nil))
    (when (file-directory-p root)
      (dolist (sub (directory-files root t "\\`[^.]"))
        (when (file-directory-p sub)
          (let ((report (expand-file-name "report.md" sub)))
            (when (file-readable-p report)
              (let* ((attrs (file-attributes report))
                     (mtime (file-attribute-modification-time attrs))
                     (mtime-sec (float-time mtime))
                     (slug (file-name-nondirectory sub))
                     (stamp (format-time-string "%Y-%m-%d %H:%M" mtime)))
                (push (list mtime-sec (format "%s  (%s)" slug stamp) report) entries)))))))
    (setq entries (sort entries (lambda (a b) (> (car a) (car b)))))
    (mapcar (lambda (item) (cons (nth 1 item) (nth 2 item))) entries)))

(defun herdr-core-honoria--open-report-file (file)
  "Open polish report FILE in a read-only buffer with clickable `file:line' links."
  (let* ((wt-dir (herdr-core-honoria--extract-report-worktree file))
         (buf (find-file-noselect file)))
    (with-current-buffer buf
      (when (fboundp 'markdown-mode)
        (unless (derived-mode-p 'markdown-mode)
          (markdown-mode)))
      (when wt-dir
        (setq-local default-directory wt-dir))
      (herdr-core-polish-report-mode 1))
    (pop-to-buffer buf)
    buf))

;;;###autoload
(defun herdr-core-polish-open-report (&optional choose-p)
  "Open a `honoria herdr polish' report in a live-updating Emacs buffer.
When called from a polish `hc' terminal buffer (or with point on one in
`*herdr-core-sidebar*'), opens its report directly unless prefix argument
CHOOSE-P is given.  Otherwise prompts from recent saved polish reports."
  (interactive "P")
  (let ((direct (unless choose-p (herdr-core-honoria--terminal-report-path))))
    (if direct
        (herdr-core-honoria--open-report-file direct)
      (let ((choices (herdr-core-honoria--list-polish-reports)))
        (unless choices
          (user-error "No polish reports found in %s" herdr-core-honoria-polish-dir))
        (let* ((sel (completing-read "Polish report: " (mapcar #'car choices) nil t))
               (path (cdr (assoc sel choices))))
          (when path
            (herdr-core-honoria--open-report-file path)))))))

(defun herdr-core-honoria-teardown ()
  "Remove Honoria workflow keybindings from `herdr-core-mode-map'."
  (dolist (binding herdr-core-honoria-keybindings)
    (define-key herdr-core-mode-map (kbd (car binding)) nil))
  (when (boundp 'herdr-core-sidebar-mode-map)
    (define-key herdr-core-sidebar-mode-map (kbd "O") nil)))

(defun herdr-core-honoria-setup ()
  "Register Honoria keybindings and transient section when `honoria' is available.
When `honoria' is not available, ensures no Honoria keybindings are exposed."
  (if (not (herdr-core-honoria-available-p))
      (herdr-core-honoria-teardown)
    (dolist (binding herdr-core-honoria-keybindings)
      (define-key herdr-core-mode-map (kbd (car binding)) (cdr binding)))
    (when (boundp 'herdr-core-sidebar-mode-map)
      (define-key herdr-core-sidebar-mode-map (kbd "O") #'herdr-core-polish-open-report))
    (unless herdr-core-honoria--transient-registered
      (transient-append-suffix 'herdr-core-transient '(0 3)
        ["Honoria Workflows"
         :if herdr-core-honoria-available-p
         ("-n" "Force new hc terminal"     "--new")
         ("-d" "Polish without push"       "--no-push")
         ("-m" "Deps without merge"        "--no-merge")
         ("-M" "Deps include major bumps"  "--include-major")
         ("P"  "Plan GitHub Issue"         herdr-core-plan-issue)
         ("W"  "Review GitHub PR"          herdr-core-review-pr)
         ("F"  "Remedy PR Notes"           herdr-core-remedy-pr)
         ("L"  "Polish PR Loop"            herdr-core-polish-pr)
         ("S"  "Polish PR Stack"           herdr-core-polish-pr-stack)
         ("D"  "Dependabot Stack"          herdr-core-deps-stack)
         ("O"  "Open Polish/Deps Report"   herdr-core-polish-open-report)])
      (setq herdr-core-honoria--transient-registered t))))

(herdr-core-honoria-setup)

(provide 'herdr-core-honoria)
;;; herdr-core-honoria.el ends here
