;;; herdr-core-agy.el --- Antigravity CLI (agy) backend for herdr-core (hc) -*- lexical-binding: t; -*-

;; Author: Bunny Lushington
;; Version: 1.0.0
;; Package-Requires: ((emacs "29.1") (herdr-core "1.0.0"))
;; Keywords: tools, terminals, agents
;; URL: https://github.com/bunnylushington/herdr-core-mode

;;; Commentary:
;; Pluggable Antigravity CLI (`agy') backend for `herdr-core-mode'.
;; Resolves `hc' terminal conversation UUIDs, formats conversation titles and
;; artifact count badges for `*herdr-core-sidebar*' and `herdr-core-status-posframe',
;; and provides interactive artifact browsers and transcript response extractors.

;;; Code:

(require 'json)
(require 'seq)
(require 'cl-lib)
(require 'subr-x)
(require 'url-util)
(require 'herdr-core)

(declare-function consult--read "consult")
(declare-function consult--file-state "consult")
(declare-function consult-ripgrep "consult")
(declare-function sqlite-available-p "sqlite")
(declare-function sqlite-open "sqlite")
(declare-function sqlite-select "sqlite")
(declare-function sqlite-close "sqlite")

(defvar consult-ripgrep-args)

(defgroup herdr-core-agy nil
  "Antigravity CLI (`agy') backend integration for `herdr-core-mode'."
  :prefix "herdr-core-agy-"
  :group 'herdr-core)

(defcustom herdr-core-agy-base-dir (expand-file-name "~/.gemini/antigravity-cli/")
  "Base directory for Antigravity CLI configuration and session data."
  :type 'directory
  :group 'herdr-core-agy)

(defcustom herdr-core-agy-asset-extensions
  '("md" "png" "jpg" "jpeg" "svg" "webp" "pdf")
  "File extensions recognized as user-facing Antigravity artifacts."
  :type '(repeat string)
  :group 'herdr-core-agy)

(defcustom herdr-core-agy-show-background-activity t
  "When non-nil, show a `⏳' badge on non-working sessions with background work.
Detects `not_fully_idle' / active child subagents in `conversation_summaries.db'
and non-MCP child OS processes under the terminal PID."
  :type 'boolean
  :group 'herdr-core-agy)

(defconst herdr-core-agy--uuid-regexp
  "\\([0-9a-f]\\{8\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{4\\}-[0-9a-f]\\{12\\}\\)"
  "Regular expression matching a standard UUID.")

;; --- Path & Metadata Helpers ---

(defun herdr-core-agy--normalize-dir (dir)
  "Return normalized expanded directory path without trailing slash for DIR."
  (when (and (stringp dir) (not (string-empty-p dir)))
    (directory-file-name (expand-file-name dir))))

(defun herdr-core-agy--uri-to-path (uri)
  "Convert a `file://' URI or path string URI into a normalized local path."
  (when (and (stringp uri) (not (string-empty-p uri)))
    (let ((raw (if (string-prefix-p "file://" uri)
                   (url-unhex-string (substring uri (length "file://")))
                 uri)))
      (herdr-core-agy--normalize-dir raw))))

(defun herdr-core-agy--parse-workspace-uris (uris-json)
  "Parse URIS-JSON (a JSON array string of `file://' URIs) into a list of paths."
  (when (and (stringp uris-json) (not (string-empty-p uris-json)))
    (let ((parsed (ignore-errors
                    (if (fboundp 'json-parse-string)
                        (json-parse-string uris-json :array-type 'list)
                      (append (json-read-from-string uris-json) nil)))))
      (delq nil (mapcar #'herdr-core-agy--uri-to-path parsed)))))

(defun herdr-core-agy--iso-to-float-time (iso-str)
  "Convert ISO-8601 timestamp string ISO-STR to float epoch seconds, or nil."
  (when (and (stringp iso-str) (not (string-empty-p iso-str)))
    (ignore-errors
      (float-time (date-to-time iso-str)))))

(defun herdr-core-agy--read-artifact-metadata (artifact-path)
  "Read `<ARTIFACT-PATH>.metadata.json' and filesystem attributes.
Return a plist `(:summary STR :updated-at STR :mtime FLOAT)'."
  (let* ((meta-file (concat artifact-path ".metadata.json"))
         (meta (when (file-readable-p meta-file)
                 (with-temp-buffer
                   (insert-file-contents meta-file)
                   (herdr-core--parse-json (buffer-string)))))
         (summary-raw (cdr (assoc 'summary meta)))
         (summary (when (and (stringp summary-raw)
                             (not (string-empty-p (string-trim summary-raw))))
                    (car (split-string (string-trim summary-raw) "\n" t))))
         (updated-at (cdr (assoc 'updatedAt meta)))
         (meta-mtime (herdr-core-agy--iso-to-float-time updated-at))
         (file-mtime (let ((attrs (file-attributes artifact-path)))
                       (and attrs (float-time (file-attribute-modification-time attrs))))))
    (list :summary summary
          :updated-at updated-at
          :mtime (or meta-mtime file-mtime 0.0))))

(defun herdr-core-agy--asset-file-p (filename)
  "Return non-nil if FILENAME is a user-facing artifact file."
  (and (not (string-prefix-p "." filename))
       (not (string-suffix-p ".metadata.json" filename))
       (let ((ext (downcase (or (file-name-extension filename) ""))))
         (member ext herdr-core-agy-asset-extensions))))

(defun herdr-core-agy--short-id (session-id)
  "Return up to the first 8 characters of SESSION-ID."
  (if (and (stringp session-id) (not (string-empty-p session-id)))
      (substring session-id 0 (min 8 (length session-id)))
    "?"))

(defun herdr-core-agy--valid-session-id-p (session-id)
  "Return non-nil if SESSION-ID is a safe single path component."
  (and (stringp session-id)
       (not (string-empty-p session-id))
       (not (string-match-p "[/\\\\]" session-id))
       (not (string= session-id "."))
       (not (string= session-id ".."))))

(defun herdr-core-agy-get-artifacts (session-id &optional include-scratch-p)
  "List user-facing artifact relative filenames for SESSION-ID."
  (when (herdr-core-agy--valid-session-id-p session-id)
    (let ((session-dir (expand-file-name (concat "brain/" session-id) herdr-core-agy-base-dir))
          (results nil))
      (when (file-directory-p session-dir)
        (dolist (file (directory-files session-dir nil "^[^.]"))
          (let ((full (expand-file-name file session-dir)))
            (when (and (file-regular-p full)
                       (herdr-core-agy--asset-file-p file))
              (push file results))))
        (when include-scratch-p
          (let ((scratch-dir (expand-file-name "scratch" session-dir)))
            (when (file-directory-p scratch-dir)
              (dolist (file (directory-files scratch-dir nil "^[^.]"))
                (let ((full (expand-file-name file scratch-dir)))
                  (when (and (file-regular-p full)
                             (not (string-suffix-p ".metadata.json" file)))
                    (push (concat "scratch/" file) results))))))))
      (nreverse results))))

(defun herdr-core-agy--extract-md-heading (md-path)
  "Extract the first top-level `# ' heading from MD-PATH, or nil."
  (when (file-readable-p md-path)
    (with-temp-buffer
      (insert-file-contents md-path nil 0 2048)
      (goto-char (point-min))
      (when (re-search-forward "^#[ \t]+\\(.+\\)$" nil t)
        (let* ((raw (string-trim (match-string 1)))
               (stripped (replace-regexp-in-string
                          "\\`\\(?:Implementation Plan\\|Walkthrough\\|Adversarial Code Review\\)[ \t]*:[ \t]*"
                          "" raw t))
               (clean (replace-regexp-in-string "`" "" stripped)))
          (and (not (string-empty-p clean)) clean))))))

(defun herdr-core-agy--first-artifact-summary (session-id)
  "Return a short fallback title from the first artifact in SESSION-ID."
  (let* ((session-dir (expand-file-name (concat "brain/" session-id) herdr-core-agy-base-dir))
         (artifacts (herdr-core-agy-get-artifacts session-id))
         (found nil))
    (while (and artifacts (not found))
      (let* ((rel (car artifacts))
             (full (expand-file-name rel session-dir))
             (heading (and (string-suffix-p ".md" (downcase rel))
                           (herdr-core-agy--extract-md-heading full)))
             (meta-file (concat full ".metadata.json")))
        (if heading
            (setq found heading)
          (when (file-readable-p meta-file)
            (with-temp-buffer
              (insert-file-contents meta-file)
              (let* ((meta (herdr-core--parse-json (buffer-string)))
                     (sum (cdr (assoc 'summary meta))))
                (when (and (stringp sum) (not (string-empty-p (string-trim sum))))
                  (setq found (car (split-string (string-trim sum) "\n" t)))))))))
      (setq artifacts (cdr artifacts)))
    found))

;; --- Session Resolution & Title Lookup ---

(declare-function herdr-core--schedule-sidebar-rerender "herdr-core")

(defvar herdr-core-agy--last-conv-cache nil
  "Cached `(MTIME . ALIST)' for `cache/last_conversations.json'.")

(defun herdr-core-agy--load-last-conversations ()
  "Load `cache/last_conversations.json' mapping directory -> session UUID."
  (let ((cache-file (expand-file-name "cache/last_conversations.json" herdr-core-agy-base-dir)))
    (when (file-readable-p cache-file)
      (let ((mtime (file-attribute-modification-time (file-attributes cache-file))))
        (if (and herdr-core-agy--last-conv-cache
                 (equal mtime (car herdr-core-agy--last-conv-cache)))
            (cdr herdr-core-agy--last-conv-cache)
          (let ((parsed (with-temp-buffer
                          (insert-file-contents cache-file)
                          (herdr-core--parse-json (buffer-string)))))
            (setq herdr-core-agy--last-conv-cache (cons mtime parsed))
            parsed))))))

(defvar herdr-core-agy--pid-session-cache (make-hash-table :test #'eql)
  "Cache mapping OS PID -> `(TIMESTAMP . SESSION-UUID)'.")

(defvar herdr-core-agy--pid-session-inflight (make-hash-table :test #'eql)
  "Set of OS PIDs currently being inspected asynchronously via `lsof'.")

(defvar herdr-core-agy--pid-bg-cache (make-hash-table :test #'eql)
  "Cache mapping OS PID -> `(TIMESTAMP . ACTIVE-P)'.")

(defvar herdr-core-agy--pid-bg-inflight (make-hash-table :test #'eql)
  "Set of OS PIDs currently being inspected asynchronously via `pgrep'/`ps'.")

(defvar herdr-core-agy--sqlite-info-cache (make-hash-table :test #'equal)
  "Cache mapping session UUID -> `(TIMESTAMP . INFO-PLIST)' for 5 seconds.")

(defvar herdr-core-agy--artifact-sidebar-cache (make-hash-table :test #'equal)
  "Cache mapping session UUID -> `(TIMESTAMP COUNT . SUMMARY)' for 5 seconds.")

(defun herdr-core-agy--refresh-pid-session-async (pid)
  "Asynchronously resolve active `agy' conversation UUID for PID via `lsof'."
  (when (and (integerp pid) (> pid 0)
             (not (gethash pid herdr-core-agy--pid-session-inflight))
             (executable-find "lsof"))
    (puthash pid t herdr-core-agy--pid-session-inflight)
    (let ((out-buf (generate-new-buffer " *hc-agy-lsof*")))
      (condition-case nil
          (make-process
           :name (format "hc-agy-lsof-%d" pid)
           :buffer out-buf
           :command (list "lsof" "-nP" "-Fn" "-p" (number-to-string pid))
           :noquery t
           :sentinel
           (lambda (proc _event)
             (when (memq (process-status proc) '(exit signal))
               (remhash pid herdr-core-agy--pid-session-inflight)
               (let ((uuid nil)
                     (prev (cdr (gethash pid herdr-core-agy--pid-session-cache))))
                 (when (and (eq (process-status proc) 'exit)
                            (zerop (process-exit-status proc))
                            (buffer-live-p out-buf))
                   (with-current-buffer out-buf
                     (goto-char (point-min))
                     (when (re-search-forward
                            (concat "/conversations/" herdr-core-agy--uuid-regexp "\\.db$")
                            nil t)
                       (setq uuid (match-string 1)))))
                 (when (buffer-live-p out-buf)
                   (kill-buffer out-buf))
                 (puthash pid (cons (float-time) uuid) herdr-core-agy--pid-session-cache)
                 (when (and (not (equal prev uuid))
                            (fboundp 'herdr-core--schedule-sidebar-rerender))
                   (herdr-core--schedule-sidebar-rerender))))))
        (error
         (remhash pid herdr-core-agy--pid-session-inflight)
         (when (buffer-live-p out-buf)
           (kill-buffer out-buf)))))))

(defun herdr-core-agy--resolve-session-from-pid (term)
  "Return cached `agy' session UUID for TERM, refreshing async if stale."
  (let* ((fg (cdr (assoc 'foreground term)))
         (pid (or (and (listp fg) (cdr (assoc 'pid fg)))
                  (cdr (assoc 'pid term)))))
    (when (and (integerp pid) (> pid 0))
      (let* ((cached (gethash pid herdr-core-agy--pid-session-cache))
             (now (float-time))
             (ttl (if (and cached (cdr cached)) 60.0 15.0)))
        (when (or (null cached) (>= (- now (car cached)) ttl))
          (herdr-core-agy--refresh-pid-session-async pid))
        (cdr cached)))))

(defun herdr-core-agy--resolve-terminal-session-id (term)
  "Resolve the Antigravity conversation UUID for `hc' terminal alist TERM."
  (or
   ;; 1. Live `agy' process open conversation DB via `lsof' (immune to stale labels)
   (herdr-core-agy--resolve-session-from-pid term)
   ;; 2. `--conversation <uuid>' or `--resume <uuid>' in terminal title or argv
   (let ((title (or (cdr (assoc 'title term)) "")))
     (when (string-match herdr-core-agy--uuid-regexp title)
       (match-string 1 title)))
   (let ((argv (cdr (assoc 'argv term))))
     (and (listp argv)
          (let ((joined (string-join (mapcar (lambda (x) (format "%s" x)) argv) " ")))
            (when (string-match herdr-core-agy--uuid-regexp joined)
              (match-string 1 joined)))))
   ;; 3. Explicit `agy_session' label on the hc terminal
   (herdr-core--terminal-label term 'agy_session)
   ;; 4. Match CWD (raw, normalized, or with trailing slash) in `cache/last_conversations.json'
   (let* ((raw-cwd (herdr-core--terminal-cwd term))
          (norm-cwd (herdr-core-agy--normalize-dir raw-cwd))
          (last-convs (and norm-cwd (herdr-core-agy--load-last-conversations))))
     (when (and norm-cwd last-convs)
       (let ((val (or (and raw-cwd (cdr (assoc (intern raw-cwd) last-convs)))
                      (cdr (assoc (intern norm-cwd) last-convs))
                      (cdr (assoc (intern (concat norm-cwd "/")) last-convs)))))
         (and (stringp val) (not (string-empty-p val)) val))))))

(defun herdr-core-agy--lookup-sqlite-info (session-id)
  "Query title, preview, and background activity for SESSION-ID in one pass.
Returns plist `(:title STR :preview STR :bg-active BOOL)' or nil (cached 5s)."
  (when (and (stringp session-id) (not (string-empty-p session-id)))
    (let* ((cached (gethash session-id herdr-core-agy--sqlite-info-cache))
           (now (float-time)))
      (if (and cached (< (- now (car cached)) 5.0))
          (cdr cached)
        (let ((db-file (expand-file-name "conversation_summaries.db" herdr-core-agy-base-dir))
              (result nil))
          (when (and (file-readable-p db-file)
                     (fboundp 'sqlite-available-p)
                     (sqlite-available-p))
            (let ((db nil))
              (unwind-protect
                  (ignore-errors
                    (setq db (sqlite-open db-file))
                    (let ((rows (sqlite-select
                                 db
                                 "SELECT title, preview, COALESCE(not_fully_idle, 0),
                                         (SELECT COUNT(*) FROM conversation_summaries
                                          WHERE parent_conversation_id = ?
                                            AND killed = 0
                                            AND (status = 'CASCADE_RUN_STATUS_RUNNING' OR not_fully_idle = 1))
                                  FROM conversation_summaries
                                  WHERE conversation_id = ?
                                  LIMIT 1"
                                 (list session-id session-id))))
                      (when rows
                        (pcase-let ((`(,title ,preview ,not-idle ,active-children) (car rows)))
                          (setq result
                                (list
                                 :title (and (stringp title)
                                             (not (string-empty-p (string-trim title)))
                                             (car (split-string (string-trim title) "\n" t)))
                                 :preview (and (stringp preview)
                                               (not (string-empty-p (string-trim preview)))
                                               (car (split-string (string-trim preview) "\n" t)))
                                 :bg-active (or (and (numberp not-idle) (> not-idle 0))
                                                (and (numberp active-children) (> active-children 0)))))))))
                (when db (ignore-errors (sqlite-close db))))))
          (puthash session-id (cons now result) herdr-core-agy--sqlite-info-cache)
          result)))))

(defun herdr-core-agy--lookup-sqlite-title (session-id)
  "Look up `(EXPLICIT-TITLE . PREVIEW)' for SESSION-ID in SQLite."
  (when-let* ((info (herdr-core-agy--lookup-sqlite-info session-id)))
    (cons (plist-get info :title) (plist-get info :preview))))

(defun herdr-core-agy--truncate-title (title &optional max-len)
  "Truncate TITLE to MAX-LEN characters (default 30)."
  (let* ((limit (or max-len 30))
         (clean (replace-regexp-in-string "[ \t\n\r]+" " " (string-trim (or title "")))))
    (if (<= (length clean) limit)
        clean
      (concat (string-trim-right (substring clean 0 (1- limit))) "…"))))

(defun herdr-core-agy--sqlite-bg-active-p (session-id)
  "Return non-nil if SESSION-ID has `not_fully_idle' or active child subagents."
  (plist-get (herdr-core-agy--lookup-sqlite-info session-id) :bg-active))

(defun herdr-core-agy--refresh-pid-bg-async (pid)
  "Asynchronously check whether PID has non-MCP child OS processes running."
  (when (and (integerp pid) (> pid 0)
             (not (gethash pid herdr-core-agy--pid-bg-inflight))
             (executable-find "pgrep"))
    (puthash pid t herdr-core-agy--pid-bg-inflight)
    (let ((out-buf (generate-new-buffer " *hc-agy-pgrep*")))
      (condition-case nil
          (make-process
           :name (format "hc-agy-bg-%d" pid)
           :buffer out-buf
           :command (list "sh" "-c"
                          (format "pids=$(pgrep -P %d 2>/dev/null); [ -n \"$pids\" ] && ps -o command= -p $pids 2>/dev/null"
                                  pid))
           :noquery t
           :sentinel
           (lambda (proc _event)
             (when (memq (process-status proc) '(exit signal))
               (remhash pid herdr-core-agy--pid-bg-inflight)
               (let ((active nil)
                     (prev (cdr (gethash pid herdr-core-agy--pid-bg-cache))))
                 (when (buffer-live-p out-buf)
                   (let ((cmds (split-string (with-current-buffer out-buf (buffer-string)) "\n" t)))
                     (setq active
                           (and (seq-some (lambda (cmd)
                                            (and (not (string-empty-p (string-trim cmd)))
                                                 (not (string-match-p "\\bmcp serve\\b" cmd))))
                                          cmds)
                                t)))
                   (kill-buffer out-buf))
                 (puthash pid (cons (float-time) active) herdr-core-agy--pid-bg-cache)
                 (when (and (not (eq prev active))
                            (fboundp 'herdr-core--schedule-sidebar-rerender))
                   (herdr-core--schedule-sidebar-rerender))))))
        (error
         (remhash pid herdr-core-agy--pid-bg-inflight)
         (when (buffer-live-p out-buf)
           (kill-buffer out-buf)))))))

(defun herdr-core-agy--pid-bg-active-p (pid)
  "Return cached non-MCP child-process status for PID and refresh async if stale."
  (when (and (integerp pid) (> pid 0))
    (let* ((cached (gethash pid herdr-core-agy--pid-bg-cache))
           (now (float-time)))
      (when (or (null cached) (>= (- now (car cached)) 10.0))
        (herdr-core-agy--refresh-pid-bg-async pid))
      (cdr cached))))

(defun herdr-core-agy--background-active-p (term session-id &optional sqlite-bg-active)
  "Return non-nil if TERM / SESSION-ID has background agents or tasks running."
  (and herdr-core-agy-show-background-activity
       (not (string= (herdr-core--effective-status term) "working"))
       (or (and (not (eq sqlite-bg-active 'unset)) sqlite-bg-active)
           (and (eq sqlite-bg-active 'unset) (herdr-core-agy--sqlite-bg-active-p session-id))
           (herdr-core-agy--pid-bg-active-p (cdr (assoc 'pid term))))))

(defun herdr-core-agy--artifact-sidebar-info (session-id)
  "Return cached `(COUNT . FIRST-SUMMARY)' for SESSION-ID (5s TTL)."
  (let* ((cached (gethash session-id herdr-core-agy--artifact-sidebar-cache))
         (now (float-time)))
    (if (and cached (< (- now (car cached)) 5.0))
        (cdr cached)
      (let* ((artifacts (herdr-core-agy-get-artifacts session-id))
             (count (length artifacts))
             (summary (and (> count 0) (herdr-core-agy--first-artifact-summary session-id)))
             (val (cons count summary)))
        (puthash session-id (cons now val) herdr-core-agy--artifact-sidebar-cache)
        val))))

(defun herdr-core-agy-get-terminal-title (term)
  "Return formatted conversation title + artifact/bg badges for `hc' TERM."
  (let ((session-id (herdr-core-agy--resolve-terminal-session-id term)))
    (when session-id
      (let* ((info (herdr-core-agy--lookup-sqlite-info session-id))
             (explicit-title (plist-get info :title))
             (preview (plist-get info :preview))
             (sqlite-bg (plist-get info :bg-active))
             (art-info (herdr-core-agy--artifact-sidebar-info session-id))
             (count (car art-info))
             (artifact-summary (cdr art-info))
             (raw-title (or explicit-title artifact-summary preview
                            (herdr-core-agy--short-id session-id)))
             (short (herdr-core-agy--truncate-title raw-title 30))
             (badge (if (> count 0) (format " (📄%d)" count) ""))
             (bg-badge (if (herdr-core-agy--background-active-p term session-id (if info sqlite-bg 'unset))
                           "⏳ "
                         "")))
        (concat bg-badge short badge)))))

;; --- Transcript Output Extraction ---

(defun herdr-core-agy--extract-transcript-response (session-id)
  "Extract latest `PLANNER_RESPONSE' content from transcript for SESSION-ID."
  (let ((transcript (expand-file-name
                     (format "brain/%s/.system_generated/logs/transcript_full.jsonl" session-id)
                     herdr-core-agy-base-dir)))
    (when (file-readable-p transcript)
      (with-temp-buffer
        (insert-file-contents transcript)
        (goto-char (point-max))
        (let ((found nil))
          (while (and (not found) (= (forward-line -1) 0))
            (let* ((line (buffer-substring-no-properties
                          (line-beginning-position) (line-end-position)))
                   (obj (herdr-core--parse-json line)))
              (when (and obj (string= (cdr (assoc 'type obj)) "PLANNER_RESPONSE"))
                (let ((content (cdr (assoc 'content obj))))
                  (when (and (stringp content)
                             (not (string-empty-p (string-trim content))))
                    (setq found (string-trim content)))))))
          found)))))

(defun herdr-core-agy-extract-output (terminal-id &optional _raw-p lines)
  "Extract the latest clean Markdown response from TERMINAL-ID."
  (let* ((term (or (herdr-core-terminal-get terminal-id)
                   `((address . ,terminal-id))))
         (session-id (herdr-core-agy--resolve-terminal-session-id term))
         (from-transcript (and session-id
                               (herdr-core-agy--extract-transcript-response session-id))))
    (or from-transcript
        (with-temp-buffer
          (when (zerop (call-process herdr-core-executable nil t nil
                                     "read" "--lines" (number-to-string (or lines 100))
                                     terminal-id))
            (string-trim (buffer-string)))))))

;;;###autoload
(defun herdr-core-agy-import-recent-output (&optional raw-p)
  "Insert the latest response from the active `herdr-core' `agy' terminal at point."
  (interactive "P")
  (let ((tid (herdr-core--get-active-terminal-id)))
    (if (not tid)
        (user-error "No active herdr-core terminal found")
      (let ((out (herdr-core-agy-extract-output tid raw-p 120)))
        (if (or (null out) (string-empty-p out))
            (user-error "No output found in terminal %s" tid)
          (insert out "\n")
          (message "Imported output from hc terminal %s." tid))))))

;;;###autoload
(defun herdr-core-agy-import-recent-output-to-buffer (&optional raw-p)
  "Open latest response from active `herdr-core' `agy' terminal in a buffer."
  (interactive "P")
  (let ((tid (herdr-core--get-active-terminal-id)))
    (if (not tid)
        (user-error "No active herdr-core terminal found")
      (let ((out (herdr-core-agy-extract-output tid raw-p 120)))
        (if (or (null out) (string-empty-p out))
            (user-error "No output found in terminal %s" tid)
          (let ((buf (get-buffer-create "*herdr-core-agy-response*")))
            (with-current-buffer buf
              (erase-buffer)
              (insert out "\n")
              (when (fboundp 'markdown-mode)
                (markdown-mode))
              (goto-char (point-min)))
            (pop-to-buffer buf)))))))

;; --- Native Artifact Collection & Dired-like Browser (*herdr-core-artifacts*) ---

(defvar-local herdr-core-artifacts--scope 'all)
(defvar-local herdr-core-artifacts--session-id nil)
(defvar-local herdr-core-artifacts--project-root nil)
(defvar-local herdr-core-artifacts--include-scratch nil)
(defvar-local herdr-core-artifacts--filter nil)

(defun herdr-core-agy--workspace-matches-project-p (workspaces project-root)
  "Return non-nil if any path in WORKSPACES matches PROJECT-ROOT."
  (let ((norm-proj (herdr-core-agy--normalize-dir project-root)))
    (when (and norm-proj workspaces)
      (seq-some (lambda (ws)
                  (let ((norm-ws (herdr-core-agy--normalize-dir ws)))
                    (and norm-ws
                         (or (string= norm-ws norm-proj)
                             (string-prefix-p (concat norm-proj "/") norm-ws)
                             (string-prefix-p (concat norm-ws "/") norm-proj)))))
                workspaces))))

(defun herdr-core-agy--list-sessions ()
  "Return a list of session plists from `conversation_summaries.db' and `brain/'."
  (let ((db-file (expand-file-name "conversation_summaries.db" herdr-core-agy-base-dir))
        (brain-dir (expand-file-name "brain" herdr-core-agy-base-dir))
        (seen (make-hash-table :test #'equal))
        (sessions nil))
    (when (and (file-readable-p db-file)
               (fboundp 'sqlite-available-p)
               (sqlite-available-p))
      (let ((db nil))
        (unwind-protect
            (progn
              (setq db (sqlite-open db-file))
              (dolist (row (sqlite-select
                            db
                            "SELECT conversation_id, title, preview, workspace_uris, last_modified_time
                             FROM conversation_summaries
                             WHERE killed = 0
                             ORDER BY last_modified_time DESC"))
                (pcase-let ((`(,sid ,title ,preview ,ws-json ,mtime-str) row))
                  (when (and (stringp sid) (not (string-empty-p sid)))
                    (puthash sid t seen)
                    (let* ((wss (herdr-core-agy--parse-workspace-uris ws-json))
                           (ws (car wss))
                           (proj (if ws (file-name-nondirectory ws) ""))
                           (clean-title (and (stringp title)
                                             (not (string-empty-p (string-trim title)))
                                             (car (split-string (string-trim title) "\n" t))))
                           (clean-prev (and (stringp preview)
                                            (not (string-empty-p (string-trim preview)))
                                            (car (split-string (string-trim preview) "\n" t))))
                           (mtime (or (herdr-core-agy--iso-to-float-time mtime-str) 0.0)))
                      (push (list :id sid
                                  :title (or clean-title clean-prev (herdr-core-agy--short-id sid))
                                  :workspaces wss
                                  :workspace ws
                                  :project proj
                                  :mtime mtime)
                            sessions))))))
          (when db (ignore-errors (sqlite-close db))))))
    (when (file-directory-p brain-dir)
      (dolist (entry (directory-files brain-dir nil "^[^.]"))
        (let ((full (expand-file-name entry brain-dir)))
          (when (and (file-directory-p full)
                     (string-match-p (concat "\\`" herdr-core-agy--uuid-regexp "\\'") entry)
                     (not (gethash entry seen)))
            (push (list :id entry
                        :title (or (herdr-core-agy--first-artifact-summary entry)
                                   (herdr-core-agy--short-id entry))
                        :workspaces nil
                        :workspace nil
                        :project ""
                        :mtime 0.0)
                  sessions)))))
    (nreverse sessions)))

(defun herdr-core-agy--collect-artifacts (&rest args)
  "Collect artifact plists sorted by recency (newest first).
Keyword ARGS:
  :session-id       Limit to a single conversation UUID.
  :project-root     Limit to sessions matching PROJECT-ROOT.
  :include-scratch-p Include `scratch/' files when non-nil.
  :filter-text      Case-insensitive substring filter."
  (let* ((session-id (plist-get args :session-id))
         (project-root (plist-get args :project-root))
         (include-scratch-p (plist-get args :include-scratch-p))
         (filter-text (let ((f (plist-get args :filter-text)))
                        (and (stringp f) (not (string-empty-p (string-trim f)))
                             (downcase (string-trim f)))))
         (brain-dir (expand-file-name "brain" herdr-core-agy-base-dir))
         (sessions (herdr-core-agy--list-sessions))
         (filtered-sessions
          (cond
           (session-id
            (or (seq-filter (lambda (s) (string= (plist-get s :id) session-id)) sessions)
                (list (list :id session-id
                            :title (or (herdr-core-agy--first-artifact-summary session-id)
                                       (substring session-id 0 (min 8 (length session-id))))
                            :workspaces nil
                            :workspace nil
                            :project ""
                            :mtime 0.0))))
           (project-root
            (seq-filter (lambda (s)
                          (herdr-core-agy--workspace-matches-project-p
                           (plist-get s :workspaces) project-root))
                        sessions))
           (t sessions)))
         (assets nil))
    (dolist (sess filtered-sessions)
      (let* ((sid (plist-get sess :id))
             (stitle (or (plist-get sess :title) ""))
             (proj (or (plist-get sess :project) ""))
             (ws (or (plist-get sess :workspace) ""))
             (sess-dir (expand-file-name sid brain-dir))
             (relpaths (herdr-core-agy-get-artifacts sid include-scratch-p)))
        (dolist (rel relpaths)
          (let* ((full-path (expand-file-name rel sess-dir))
                 (meta (herdr-core-agy--read-artifact-metadata full-path))
                 (mtime (let ((m (plist-get meta :mtime)))
                          (if (and (numberp m) (> m 0)) m (or (plist-get sess :mtime) 0.0))))
                 (date-str (if (> mtime 0)
                               (format-time-string "%Y-%m-%d %H:%M" (seconds-to-time mtime))
                             "unknown"))
                 (summary (or (plist-get meta :summary) ""))
                 (haystack (downcase (concat proj " " stitle " " rel " " summary))))
            (when (or (null filter-text)
                      (string-match-p (regexp-quote filter-text) haystack))
              (push (list :path full-path
                          :relpath rel
                          :session-id sid
                          :session-title stitle
                          :project proj
                          :workspace ws
                          :summary summary
                          :mtime mtime
                          :date-str date-str)
                    assets))))))
    (sort assets (lambda (a b) (> (plist-get a :mtime) (plist-get b :mtime))))))

(defun herdr-core-artifacts--insert-banner ()
  "Insert scope, filter, and keybinding hints in `*herdr-core-artifacts*'."
  (let ((inhibit-read-only t)
        (scope-str (pcase herdr-core-artifacts--scope
                     ('terminal (format "Terminal (%s)"
                                        (herdr-core-agy--short-id
                                         herdr-core-artifacts--session-id)))
                     ('project (format "Project (%s)"
                                       (if herdr-core-artifacts--project-root
                                           (file-name-nondirectory
                                            (herdr-core-agy--normalize-dir herdr-core-artifacts--project-root))
                                         "?")))
                     (_ "All Sessions")))
        (scratch-str (if herdr-core-artifacts--include-scratch "on" "off"))
        (filter-str (if herdr-core-artifacts--filter
                        (format " | Filter: %s" herdr-core-artifacts--filter)
                      "")))
    (save-excursion
      (let* ((fake-ov (seq-find (lambda (o) (overlay-get o 'fake-header))
                                (overlays-in (point-min) (point-max))))
             (ov-start (and fake-ov (overlay-start fake-ov)))
             (ov-end (and fake-ov (overlay-end fake-ov))))
        (goto-char (point-min))
        (insert
         (propertize (format " Scope: %s" scope-str) 'face 'bold)
         (propertize (format " | Scratch: %s%s\n" scratch-str filter-str) 'face 'shadow)
         (propertize " [RET] open       [SPC] preview    [o] other-win    [1/2/3] scope\n"
                     'face 'shadow)
         (propertize " [s]   scratch    [/]   filter     [w] copy         [D]     delete\n"
                     'face 'shadow)
         (propertize " [R]   ripgrep    [g]   refresh    [>] handoff      [q]     quit\n\n"
                     'face 'shadow))
        (when (and fake-ov ov-start ov-end)
          (let ((inserted-len (- (point) (point-min))))
            (move-overlay fake-ov
                          (+ ov-start inserted-len)
                          (+ ov-end inserted-len))))))))

(defun herdr-core-artifacts--populate ()
  "Populate `tabulated-list-entries' in `*herdr-core-artifacts*'."
  (let* ((assets (herdr-core-agy--collect-artifacts
                  :session-id (when (eq herdr-core-artifacts--scope 'terminal)
                                herdr-core-artifacts--session-id)
                  :project-root (when (eq herdr-core-artifacts--scope 'project)
                                  herdr-core-artifacts--project-root)
                  :include-scratch-p herdr-core-artifacts--include-scratch
                  :filter-text herdr-core-artifacts--filter)))
    (setq tabulated-list-entries
          (mapcar
           (lambda (asset)
             (list asset
                   (vector
                    (propertize (plist-get asset :date-str) 'face 'shadow)
                    (propertize (herdr-core-agy--truncate-title (plist-get asset :project) 16)
                                'face 'font-lock-type-face)
                    (herdr-core-agy--truncate-title (plist-get asset :session-title) 26)
                    (propertize (herdr-core-agy--truncate-title (plist-get asset :relpath) 28)
                                'face 'font-lock-function-name-face)
                    (propertize (replace-regexp-in-string
                                 "[ \t\n\r]+" " " (or (plist-get asset :summary) ""))
                                'face 'font-lock-doc-face))))
           assets))
    (kill-local-variable 'header-line-format)
    (tabulated-list-init-header)
    (tabulated-list-print t)
    (herdr-core-artifacts--insert-banner)
    (goto-char (point-min))
    (while (and (not (eobp)) (not (tabulated-list-get-id)))
      (forward-line 1))))

(defun herdr-core-artifacts-refresh ()
  "Refresh the `*herdr-core-artifacts*' buffer."
  (interactive)
  (when (derived-mode-p 'herdr-core-artifacts-mode)
    (herdr-core-artifacts--populate)))

(defun herdr-core-artifacts-open ()
  "Open the artifact at point."
  (interactive)
  (let* ((asset (tabulated-list-get-id))
         (path (and asset (plist-get asset :path))))
    (if (and path (file-exists-p path))
        (find-file path)
      (user-error "No artifact at point"))))

(defun herdr-core-artifacts-open-other-window ()
  "Open the artifact at point in another window."
  (interactive)
  (let* ((asset (tabulated-list-get-id))
         (path (and asset (plist-get asset :path))))
    (if (and path (file-exists-p path))
        (find-file-other-window path)
      (user-error "No artifact at point"))))

(defun herdr-core-artifacts-preview ()
  "Preview the artifact at point in another window without leaving the browser."
  (interactive)
  (let* ((asset (tabulated-list-get-id))
         (path (and asset (plist-get asset :path))))
    (if (and path (file-exists-p path))
        (let ((buf (find-file-noselect path)))
          (display-buffer buf '(display-buffer-use-some-window (inhibit-same-window . t))))
      (user-error "No artifact at point"))))

(defun herdr-core-artifacts-copy-path ()
  "Copy the full file path of the artifact at point to the kill ring."
  (interactive)
  (let* ((asset (tabulated-list-get-id))
         (path (and asset (plist-get asset :path))))
    (if path
        (progn
          (kill-new path)
          (message "Copied: %s" (abbreviate-file-name path)))
      (user-error "No artifact at point"))))

(defun herdr-core-artifacts-delete ()
  "Delete the artifact at point (and its `.metadata.json' if present)."
  (interactive)
  (let* ((asset (tabulated-list-get-id))
         (path (and asset (plist-get asset :path)))
         (rel (and asset (plist-get asset :relpath))))
    (if (not (and path (file-exists-p path)))
        (user-error "No artifact at point")
      (when (yes-or-no-p (format "Delete artifact %s? " rel))
        (delete-file path)
        (let ((meta (concat path ".metadata.json")))
          (when (file-exists-p meta)
            (delete-file meta)))
        (herdr-core-artifacts-refresh)
        (message "Deleted %s" rel)))))

(defun herdr-core-artifacts-toggle-scratch ()
  "Toggle inclusion of `scratch/' files in `*herdr-core-artifacts*'."
  (interactive)
  (setq-local herdr-core-artifacts--include-scratch
              (not herdr-core-artifacts--include-scratch))
  (herdr-core-artifacts-refresh))

(defun herdr-core-artifacts-scope-terminal ()
  "Switch `*herdr-core-artifacts*' scope to the current terminal session."
  (interactive)
  (unless herdr-core-artifacts--session-id
    (let* ((tid (herdr-core--get-active-terminal-id))
           (term (and tid (or (herdr-core-terminal-get tid) `((address . ,tid))))))
      (setq-local herdr-core-artifacts--session-id
                  (and term (herdr-core-agy--resolve-terminal-session-id term)))))
  (if (not herdr-core-artifacts--session-id)
      (user-error "No terminal session associated with current context")
    (setq-local herdr-core-artifacts--scope 'terminal)
    (herdr-core-artifacts-refresh)))

(defun herdr-core-artifacts-scope-project ()
  "Switch `*herdr-core-artifacts*' scope to the current project."
  (interactive)
  (unless herdr-core-artifacts--project-root
    (setq-local herdr-core-artifacts--project-root (herdr-core--project-root)))
  (if (not herdr-core-artifacts--project-root)
      (user-error "No project root associated with current context")
    (setq-local herdr-core-artifacts--scope 'project)
    (herdr-core-artifacts-refresh)))

(defun herdr-core-artifacts-scope-all ()
  "Switch `*herdr-core-artifacts*' scope to all sessions."
  (interactive)
  (setq-local herdr-core-artifacts--scope 'all)
  (herdr-core-artifacts-refresh))

(defun herdr-core-artifacts-filter (text)
  "Filter `*herdr-core-artifacts*' by TEXT (empty string clears filter)."
  (interactive
   (list (read-string "Filter artifacts (empty to clear): "
                      herdr-core-artifacts--filter)))
  (setq-local herdr-core-artifacts--filter
              (and (stringp text)
                   (not (string-empty-p (string-trim text)))
                   (string-trim text)))
  (herdr-core-artifacts-refresh))

(defun herdr-core-artifacts-send-to-terminal ()
  "Send the artifact at point to a live or new `hc' terminal."
  (interactive)
  (let* ((asset (tabulated-list-get-id))
         (path (and asset (plist-get asset :path)))
         (rel (and asset (plist-get asset :relpath))))
    (unless (and path (file-exists-p path))
      (user-error "No artifact at point"))
    (let* ((target (herdr-core--select-terminal-target
                    (format "Send %s to" rel) nil "[New Terminal]"))
           (ws (or (seq-find (lambda (d) (and (stringp d) (file-directory-p d)))
                             (list (plist-get asset :workspace)
                                   herdr-core-artifacts--project-root
                                   (herdr-core--project-root)))
                   default-directory))
           (proj (or (and (stringp (plist-get asset :project))
                          (not (string-empty-p (plist-get asset :project)))
                          (plist-get asset :project))
                     (herdr-core--project-name ws)
                     "project"))
           (instr (read-string
                   "Instruction (optional): "
                   (format "Please review/act on the artifact `%s`." path)))
           (tid (if (eq target 'new)
                    (let ((addr (herdr-core--spawn-agent-terminal
                                 proj ws
                                 (format "artifact: %s" (file-name-base rel))
                                 (herdr-core--sanitize-name (format "art-%s" (file-name-base rel)))
                                 t)))
                      (unless addr (error "Failed to spawn terminal"))
                      addr)
                  target))
           (prompt (if (string-empty-p (string-trim instr))
                       (format "Please inspect `%s`." path)
                     (if (string-match-p (regexp-quote path) instr)
                         instr
                       (format "%s\n\nArtifact: `%s`" instr path)))))
      (herdr-core--dispatch-to-terminal tid (eq target 'new) prompt rel))))

(defvar herdr-core-artifacts-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "RET") #'herdr-core-artifacts-open)
    (define-key map (kbd "f") #'herdr-core-artifacts-open)
    (define-key map [mouse-1] #'herdr-core-artifacts-open)
    (define-key map (kbd "o") #'herdr-core-artifacts-open-other-window)
    (define-key map (kbd "SPC") #'herdr-core-artifacts-preview)
    (define-key map (kbd "v") #'herdr-core-artifacts-preview)
    (define-key map (kbd "w") #'herdr-core-artifacts-copy-path)
    (define-key map (kbd "d") #'herdr-core-artifacts-delete)
    (define-key map (kbd "D") #'herdr-core-artifacts-delete)
    (define-key map (kbd ">") #'herdr-core-artifacts-send-to-terminal)
    (define-key map (kbd "s") #'herdr-core-artifacts-toggle-scratch)
    (define-key map (kbd "1") #'herdr-core-artifacts-scope-terminal)
    (define-key map (kbd "2") #'herdr-core-artifacts-scope-project)
    (define-key map (kbd "3") #'herdr-core-artifacts-scope-all)
    (define-key map (kbd "/") #'herdr-core-artifacts-filter)
    (define-key map (kbd "R") #'herdr-core-agy-search-artifacts)
    (define-key map (kbd "g") #'herdr-core-artifacts-refresh)
    map)
  "Keymap for `herdr-core-artifacts-mode'.")

(define-derived-mode herdr-core-artifacts-mode tabulated-list-mode "HC-Artifacts"
  "Major mode for browsing Antigravity artifacts in a Dired-like table."
  (setq tabulated-list-format
        [("Date" 16 t)
         ("Project" 16 t)
         ("Session" 26 t)
         ("Artifact" 28 t)
         ("Summary" 0 t)])
  (setq tabulated-list-padding 1)
  (setq tabulated-list-sort-key '("Date" . t))
  (hl-line-mode 1))

;;;###autoload
(defun herdr-core-agy-artifacts-panel (&optional scope session-id project-root)
  "Open `*herdr-core-artifacts*' with SCOPE (`terminal', `project', or `all')."
  (interactive)
  (let ((buf (get-buffer-create "*herdr-core-artifacts*"))
        (resolved-sid session-id)
        (resolved-proj project-root))
    (unless (or resolved-sid resolved-proj)
      (when-let* ((tid (herdr-core--get-active-terminal-id))
                  (term (or (herdr-core-terminal-get tid) `((address . ,tid)))))
        (setq resolved-sid (herdr-core-agy--resolve-terminal-session-id term))
        (setq resolved-proj (herdr-core--terminal-cwd term))))
    (unless resolved-proj
      (setq resolved-proj (herdr-core--project-root)))
    (with-current-buffer buf
      (unless (eq major-mode 'herdr-core-artifacts-mode)
        (herdr-core-artifacts-mode))
      (setq-local herdr-core-artifacts--scope (or scope (if resolved-proj 'project 'all)))
      (setq-local herdr-core-artifacts--session-id resolved-sid)
      (setq-local herdr-core-artifacts--project-root resolved-proj)
      (herdr-core-artifacts--populate))
    (pop-to-buffer buf)))

;; --- Interactive Artifact Browsers ---

;;;###autoload
(defun herdr-core-agy-browse-focused-terminal ()
  "Browse artifacts belonging to the currently focused `herdr-core' `agy' terminal."
  (interactive)
  (let* ((tid (herdr-core--get-active-terminal-id))
         (term (and tid (or (herdr-core-terminal-get tid) `((address . ,tid)))))
         (session-id (and term (herdr-core-agy--resolve-terminal-session-id term))))
    (if (not session-id)
        (call-interactively #'herdr-core-agy-browse)
      (let* ((session-dir (expand-file-name (concat "brain/" session-id) herdr-core-agy-base-dir))
             (artifacts (herdr-core-agy-get-artifacts session-id)))
        (cond
         ((null artifacts)
          (call-interactively #'herdr-core-agy-browse))
         ((= (length artifacts) 1)
          (find-file (expand-file-name (car artifacts) session-dir)))
         (t
          (let ((chosen (completing-read
                         (format "Artifact (%s): " (herdr-core-agy--short-id session-id))
                         artifacts nil t)))
            (when (and chosen (not (string-empty-p chosen)))
              (find-file (expand-file-name chosen session-dir))))))))))

;;;###autoload
(defun herdr-core-agy-browse ()
  "Browse Antigravity artifacts for current project in `*herdr-core-artifacts*'."
  (interactive)
  (let* ((tid (herdr-core--get-active-terminal-id))
         (term (and tid (or (herdr-core-terminal-get tid) `((address . ,tid)))))
         (sid (and term (herdr-core-agy--resolve-terminal-session-id term)))
         (proj (or (and term (herdr-core--terminal-cwd term))
                   (herdr-core--project-root))))
    (herdr-core-agy-artifacts-panel (if proj 'project 'all) sid proj)))

;;;###autoload
(defun herdr-core-agy-browse-all ()
  "Browse all Antigravity artifacts in `*herdr-core-artifacts*'."
  (interactive)
  (herdr-core-agy-artifacts-panel 'all))

;;;###autoload
(defun herdr-core-agy-search-artifacts ()
  "Full-text search across Antigravity artifacts using `consult-ripgrep'."
  (interactive)
  (if (fboundp 'consult-ripgrep)
      (consult-ripgrep (expand-file-name "brain" herdr-core-agy-base-dir))
    (user-error "Command `consult-ripgrep' is not available")))

;; --- Rule Discovery (GEMINI.md / AGENTS.md) ---

(defun herdr-core-agy--dir-chain (root leaf)
  "Return ordered list of directories from ROOT down to LEAF."
  (let* ((norm-root (herdr-core-agy--normalize-dir root))
         (norm-leaf (herdr-core-agy--normalize-dir leaf)))
    (if (or (null norm-root) (null norm-leaf)
            (not (or (string= norm-root norm-leaf)
                     (string-prefix-p (concat norm-root "/") norm-leaf))))
        (delq nil (list norm-leaf))
      (let ((cur norm-leaf)
            (chain nil))
        (while (and cur (not (string-empty-p cur)))
          (push cur chain)
          (if (string= cur norm-root)
              (setq cur nil)
            (let ((parent (directory-file-name (file-name-directory cur))))
              (setq cur (if (string= parent cur) nil parent)))))
        chain))))

(defun herdr-core-agy--collect-rule-files (cwd)
  "Return alist of `(SCOPE . FILE-PATH)' for rule files active in CWD."
  (let* ((gemini-home (expand-file-name "~/.gemini"))
         (global-candidates
          (append
           (list (expand-file-name "GEMINI.md" gemini-home)
                 (expand-file-name "AGENTS.md" gemini-home)
                 (expand-file-name "GEMINI.md" herdr-core-agy-base-dir)
                 (expand-file-name "AGENTS.md" herdr-core-agy-base-dir))
           (when (file-directory-p (expand-file-name "rules" gemini-home))
             (directory-files (expand-file-name "rules" gemini-home) t "\\.md\\'"))))
         (norm-cwd (herdr-core-agy--normalize-dir cwd))
         (git-root (and norm-cwd (locate-dominating-file norm-cwd ".git")))
         (dirs (and norm-cwd (herdr-core-agy--dir-chain (or git-root norm-cwd) norm-cwd)))
         (seen (make-hash-table :test #'equal))
         (results nil))
    (cl-flet ((add-rule (scope path)
                (when (and path (file-regular-p path) (file-readable-p path))
                  (let ((true (file-truename path)))
                    (unless (gethash true seen)
                      (puthash true t seen)
                      (push (cons scope path) results))))))
      (dolist (f global-candidates)
        (add-rule "global" f))
      (dolist (dir dirs)
        (dolist (rel '("AGENTS.md" ".agents/AGENTS.md" "GEMINI.md" ".gemini/GEMINI.md"))
          (add-rule "workspace" (expand-file-name rel dir)))
        (dolist (rdir '(".agent/rules" ".gemini/rules"))
          (let ((full-rdir (expand-file-name rdir dir)))
            (when (file-directory-p full-rdir)
              (dolist (f (directory-files full-rdir t "\\.md\\'"))
                (add-rule "workspace" f)))))))
    (nreverse results)))

;;;###autoload
(defun herdr-core-agy-browse-rules ()
  "List and open `GEMINI.md' / `AGENTS.md' rule files active for a terminal."
  (interactive)
  (let* ((tid (herdr-core--prompt-target-terminal "Inspect rules for terminal"))
         (term (and tid (or (herdr-core-terminal-get tid)
                            (seq-find (lambda (it)
                                        (string= (cdr (assoc 'address it)) tid))
                                      herdr-core--terminals-cache))))
         (cwd (or (and term (herdr-core--terminal-cwd term))
                  (herdr-core--project-root)
                  default-directory))
         (rules (herdr-core-agy--collect-rule-files cwd)))
    (if (null rules)
        (message "No GEMINI.md or AGENTS.md rule files found for %s" (abbreviate-file-name cwd))
      (let* ((choices (mapcar (lambda (cell)
                                (cons (format "[%-9s] %s"
                                              (car cell)
                                              (abbreviate-file-name (cdr cell)))
                                      (cdr cell)))
                              rules))
             (sel (completing-read
                   (format "Rules for %s (%s): " (or tid "cwd") (file-name-nondirectory (directory-file-name cwd)))
                   (mapcar #'car choices)
                   nil t)))
        (when-let* ((path (cdr (assoc sel choices))))
          (find-file path))))))

;; --- Register Backend with `herdr-core' ---

(herdr-core-register-backend
 (make-herdr-core-backend
  :name 'agy
  :get-artifacts #'herdr-core-agy-get-artifacts
  :extract-output #'herdr-core-agy-extract-output
  :get-session-title #'herdr-core-agy-get-terminal-title
  :get-session-id #'herdr-core-agy--resolve-terminal-session-id
  :agent-name "agy"))

(provide 'herdr-core-agy)
;;; herdr-core-agy.el ends here
