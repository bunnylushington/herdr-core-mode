;;; herdr-core-test.el --- ERT tests for herdr-core-mode -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdr-core)
(require 'herdr-core-agy)
(require 'herdr-core-honoria)

(ert-deftest herdr-core-test-rpc-request-and-json-parse ()
  "Verify JSON-RPC 2.0 request serialization and terminal.list response parsing."
  (let* ((req (herdr-core-rpc-request-string 42 "terminal.list" nil))
         (parsed-req (herdr-core--parse-json req)))
    (should (equal (cdr (assoc 'jsonrpc parsed-req)) "2.0"))
    (should (equal (cdr (assoc 'id parsed-req)) 42))
    (should (equal (cdr (assoc 'method parsed-req)) "terminal.list")))
  (cl-letf (((symbol-function 'herdr-core--run-cli)
             (lambda (args)
               (when (equal args '("ls" "--json"))
                 '((hidden_finished . 0)
                   (terminals . (((address . "t1")
                                  (agent . "agy")
                                  (cwd . "/Users/bunnylushington/workspace/tollbooth")
                                  (state . "live")
                                  (status . "working")
                                  (labels . ((project . "tollbooth")
                                             (role . "developer")))))))))))
    (let ((terms (herdr-core-terminal-list)))
      (should (= (length terms) 1))
      (should (equal (herdr-core--terminal-project (car terms)) "tollbooth"))
      (should (equal (herdr-core--terminal-label (car terms) 'role) "developer"))
      (should (equal (herdr-core--effective-status (car terms)) "working"))
      (should (equal (herdr-core--effective-status
                      '((state . "live")
                        (status . ((app . "antigravity") (state . "done")))))
                     "done")))))

(ert-deftest herdr-core-test-sidebar-render ()
  "Verify *herdr-core-sidebar* renders project groups, status icons, and session titles."
  (let ((terms '(((address . "t1")
                  (name . "dev")
                  (agent . "agy")
                  (cwd . "/Users/bunnylushington/workspace/tollbooth")
                  (state . "live")
                  (status . "working")
                  (labels . ((project . "tollbooth")
                             (role . "developer")
                             (agy_session . "11111111-2222-3333-4444-555555555555"))))))
        (herdr-core--focused-terminal-id "t1"))
    (cl-letf (((symbol-function 'herdr-core-agy-get-terminal-title)
               (lambda (_term) "Simplifying PR #202 (📄2)")))
      (with-temp-buffer
        (herdr-core-sidebar-mode)
        (herdr-core--render-sidebar-buffer (current-buffer) terms)
        (let ((content (buffer-string)))
          (should (string-match-p "📂 tollbooth" content))
          (should (string-match-p "🏃 • developer (t1)" content))
          (should (string-match-p "Simplifying PR #202 (📄2)" content))
          (goto-char (point-min))
          (search-forward "developer (t1)")
          (should (equal (get-text-property (point) 'herdr-core-address) "t1")))))))

(ert-deftest herdr-core-test-session-resurrection-args ()
  "Verify herdr-core--build-resurrect-args constructs `hc run ... agy --resume <uuid>'."
  (let* ((entry '((address . "t2")
                  (name . "tb-dev")
                  (project . "tollbooth")
                  (role . "developer")
                  (cwd . "/Users/bunnylushington/workspace/tollbooth")
                  (app . "agy")
                  (session_id . "5eb54ad3-909d-4c92-a6e3-e51360db574a")))
         (args (herdr-core--build-resurrect-args entry)))
    (should (equal args
                   '("run" "--bg" "--keep" "--json"
                     "--cwd" "/Users/bunnylushington/workspace/tollbooth"
                     "--label" "project=tollbooth"
                     "--label" "app=agy"
                     "--name" "tb-dev"
                     "--label" "role=developer"
                     "--label" "agy_session=5eb54ad3-909d-4c92-a6e3-e51360db574a"
                     "agy" "--resume" "5eb54ad3-909d-4c92-a6e3-e51360db574a")))))

(ert-deftest herdr-core-test-events-filter-and-tab-bar ()
  "Verify streaming JSON lines from `hc events --json' update the tab-bar indicator."
  (let ((herdr-core--focused-terminal-id "t1")
        (herdr-core--events-refresh-inflight nil)
        (herdr-core--events-refresh-pending nil))
    (cl-letf (((symbol-function 'herdr-core-terminal-list-async)
               (lambda (cb &optional _)
                 (funcall cb
                          '(((address . "t1")
                             (state . "live")
                             (status . "working")
                             (labels . ((project . ".emacs.d"))))
                            ((address . "t2")
                             (state . "live")
                             (status . "idle")
                             (labels . ((project . "tollbooth"))))))))
              ((symbol-function 'herdr-core--persist-sessions)
               (lambda (&rest _) nil)))
      (setq herdr-core--events-partial ""
            herdr-core--events-refresh-timer nil)
      (herdr-core--events-filter
       nil "{\"seq\":1,\"type\":\"status\",\"terminal\":\"t1\"}\n")
      (should (timerp herdr-core--events-refresh-timer))
      (cancel-timer herdr-core--events-refresh-timer)
      (herdr-core--flush-events-refresh)
      (should (string-match-p "\\[HC: 📂 \\.emacs\\.d | 🏃 1 💤 1\\]"
                              herdr-core-tab-bar-string)))))

(ert-deftest herdr-core-test-agy-session-resolution ()
  "Verify resolving Antigravity session UUIDs from labels, title, and argv."
  (let ((term-from-label '((address . "t1")
                           (labels . ((agy_session . "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")))))
        (term-from-title '((address . "t2")
                           (title . "agy --conversation 12345678-1234-1234-1234-123456789abc")))
        (term-from-argv  '((address . "t3")
                           (argv . ("agy" "--resume" "99999999-8888-7777-6666-555555555555")))))
    (should (equal (herdr-core-agy--resolve-terminal-session-id term-from-label)
                   "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"))
    (should (equal (herdr-core-agy--resolve-terminal-session-id term-from-title)
                   "12345678-1234-1234-1234-123456789abc"))
    (should (equal (herdr-core-agy--resolve-terminal-session-id term-from-argv)
                   "99999999-8888-7777-6666-555555555555"))))

(ert-deftest herdr-core-test-sidebar-up-down-navigation ()
  "Verify up/down navigation in *herdr-core-sidebar* jumps between sessions and auto-focuses."
  (let ((terms '(((address . "t1")
                  (name . "dev")
                  (state . "live")
                  (status . "working")
                  (labels . ((project . "tollbooth") (role . "developer"))))
                 ((address . "t2")
                  (name . "api")
                  (state . "live")
                  (status . "idle")
                  (labels . ((project . "factotum") (role . "reviewer"))))))
        (herdr-core--focused-terminal-id "t1")
        (attached nil))
    (cl-letf (((symbol-function 'herdr-core-agy-get-terminal-title)
               (lambda (_term) "Session Topic"))
              ((symbol-function 'herdr-core-attach)
               (lambda (tid &optional _frame no-select)
                 (setq herdr-core--focused-terminal-id tid)
                 (push (cons tid no-select) attached))))
      (with-temp-buffer
        (herdr-core-sidebar-mode)
        (herdr-core--render-sidebar-buffer (current-buffer) terms)
        (should (equal (get-text-property (point) 'herdr-core-address) "t1"))
        (herdr-core-sidebar-next-session)
        (should (equal (get-text-property (point) 'herdr-core-address) "t2"))
        (should (equal (car attached) '("t2" . t)))
        (herdr-core-sidebar-prev-session)
        (should (equal (get-text-property (point) 'herdr-core-address) "t1"))
        (should (equal (car attached) '("t1" . t)))))))

(ert-deftest herdr-core-test-artifacts-collect-and-render ()
  "Verify native artifact metadata parsing, filtering, and tabulated-list rendering."
  (let* ((tmp-dir (make-temp-file "hc-agy-test-" t))
         (sid "11111111-2222-3333-4444-555555555555")
         (sess-dir (expand-file-name (concat "brain/" sid) tmp-dir))
         (scratch-dir (expand-file-name "scratch" sess-dir))
         (herdr-core-agy-base-dir tmp-dir))
    (unwind-protect
        (progn
          (make-directory scratch-dir t)
          (with-temp-file (expand-file-name "plan.md" sess-dir)
            (insert "# Plan\n"))
          (with-temp-file (expand-file-name "plan.md.metadata.json" sess-dir)
            (insert "{\"summary\":\"Design doc\",\"updatedAt\":\"2026-11-14T10:00:00Z\"}"))
          (with-temp-file (expand-file-name "notes.md" scratch-dir)
            (insert "# Scratch\n"))
          (cl-letf (((symbol-function 'herdr-core-agy--list-sessions)
                     (lambda ()
                       (list (list :id sid
                                   :title "Test Session"
                                   :workspaces (list "/tmp/myproj")
                                   :workspace "/tmp/myproj"
                                   :project "myproj"
                                   :mtime 1000.0)))))
            (let ((meta (herdr-core-agy--read-artifact-metadata
                         (expand-file-name "plan.md" sess-dir))))
              (should (equal (plist-get meta :summary) "Design doc"))
              (should (> (plist-get meta :mtime) 0)))
            (let ((no-scratch (herdr-core-agy--collect-artifacts :session-id sid))
                  (with-scratch (herdr-core-agy--collect-artifacts
                                 :session-id sid :include-scratch-p t))
                  (filtered (herdr-core-agy--collect-artifacts
                             :session-id sid :filter-text "design")))
              (should (= (length no-scratch) 1))
              (should (equal (plist-get (car no-scratch) :relpath) "plan.md"))
              (should (= (length with-scratch) 2))
              (should (= (length filtered) 1)))
            (with-temp-buffer
              (herdr-core-artifacts-mode)
              (setq-local herdr-core-artifacts--scope 'terminal)
              (setq-local herdr-core-artifacts--session-id sid)
              (herdr-core-artifacts--populate)
              (let ((content (buffer-string)))
                (should (string-match-p "myproj" content))
                (should (string-match-p "Test Session" content))
                (should (string-match-p "plan\\.md" content))
                (should (string-match-p "Design doc" content))))))
      (delete-directory tmp-dir t))))

(ert-deftest herdr-core-test-review-naming-and-target-selection ()
  "Verify reviewer auto-naming, prompt building, and smart target defaulting."
  (should (equal (herdr-core--review-terminal-name "factotum" '((name . "dev")) "feat/gql-fix")
                 '("review: feat/gql-fix" . "rev-feat-gql-fix")))
  (should (equal (herdr-core--review-terminal-name "factotum" '((name . "workflow")) "main")
                 '("review: workflow" . "rev-workflow")))
  (let ((p (herdr-core--build-review-prompt 'uncommitted "/tmp/proj" "Check auth")))
    (should (string-match-p "git diff" p))
    (should (string-match-p "Check auth" p)))
  (let ((terms '(((address . "t1") (name . "dev") (state . "live") (status . "idle")
                  (labels . ((project . "proj"))))
                 ((address . "t2") (name . "rev-feat") (state . "live") (status . "done")
                  (labels . ((project . "proj") (role . "review: feat"))))))
        (captured-default nil))
    (cl-letf (((symbol-function 'herdr-core-terminal-list) (lambda (&optional _) terms))
              ((symbol-function 'herdr-core-terminal-get)
               (lambda (id) (seq-find (lambda (x) (string= (cdr (assoc 'address x)) id)) terms)))
              ((symbol-function 'completing-read)
               (lambda (_prompt coll _pred _req _init _hist def)
                 (setq captured-default def)
                 (car coll))))
      ;; When previous reviewer t2 is live, it becomes default
      (should (equal (herdr-core--select-terminal-target "Review target" "t1" "[New Reviewer]" "t2")
                     "t2"))
      (should (string-match-p "review: feat (t2)" captured-default))
      ;; When previous reviewer t99 is NOT live, [New Reviewer] becomes default
      (should (eq (herdr-core--select-terminal-target "Review target" "t1" "[New Reviewer]" "t99")
                  'new))
      (should (equal captured-default "[New Reviewer]")))))

(ert-deftest herdr-core-test-extract-terminal-input ()
  "Verify extraction of typed prompt text from `hc read' output."
  (should (null (herdr-core--extract-input-from-string
                 "output line\n────────────────────\n>\n────────────────────\n")))
  (should (equal (herdr-core--extract-input-from-string
                  "output line\n────────────────────\n> refactor auth\n────────────────────\n")
                 "refactor auth"))
  (should (equal (herdr-core--extract-input-from-string
                  "────────────────────\n> line one\n  line two\n────────────────────\n")
                 "line one\nline two")))

(ert-deftest herdr-core-test-collect-rule-files ()
  "Verify workspace rule discovery walks from git root to cwd."
  (let* ((tmp-dir (make-temp-file "hc-rules-test-" t))
         (git-dir (expand-file-name ".git" tmp-dir))
         (sub-dir (expand-file-name "sub/pkg" tmp-dir))
         (herdr-core-agy-base-dir (expand-file-name "empty-agy" tmp-dir)))
    (unwind-protect
        (progn
          (make-directory git-dir t)
          (make-directory (expand-file-name ".agents" tmp-dir) t)
          (make-directory sub-dir t)
          (with-temp-file (expand-file-name "AGENTS.md" tmp-dir) (insert "# root"))
          (with-temp-file (expand-file-name ".agents/AGENTS.md" tmp-dir) (insert "# dot-agents"))
          (with-temp-file (expand-file-name "GEMINI.md" sub-dir) (insert "# sub"))
          (let* ((rules (herdr-core-agy--collect-rule-files sub-dir))
                 (ws-paths (mapcar #'cdr (seq-filter (lambda (c) (string= (car c) "workspace")) rules))))
            (should (member (file-truename (expand-file-name "AGENTS.md" tmp-dir))
                            (mapcar #'file-truename ws-paths)))
            (should (member (file-truename (expand-file-name ".agents/AGENTS.md" tmp-dir))
                            (mapcar #'file-truename ws-paths)))
            (should (member (file-truename (expand-file-name "GEMINI.md" sub-dir))
                            (mapcar #'file-truename ws-paths)))))
      (delete-directory tmp-dir t))))

(ert-deftest herdr-core-test-per-terminal-drafts ()
  "Verify per-terminal prompt drafts isolate and clear independently."
  (let* ((tmp-dir (make-temp-file "hc-draft-test-" t))
         (herdr-core-prompt-draft-file (expand-file-name "draft.md" tmp-dir)))
    (unwind-protect
        (progn
          (should (equal (herdr-core-prompt--draft-file "t1")
                         (expand-file-name "draft-t1.md" tmp-dir)))
          (with-temp-file (herdr-core-prompt--draft-file "t1") (insert "draft one"))
          (with-temp-file (herdr-core-prompt--draft-file "t2") (insert "draft two"))
          (should (equal (herdr-core-prompt--load-draft "t1") "draft one"))
          (should (equal (herdr-core-prompt--load-draft "t2") "draft two"))
          (herdr-core-prompt--clear-draft "t1")
          (should (null (herdr-core-prompt--load-draft "t1")))
          (should (equal (herdr-core-prompt--load-draft "t2") "draft two")))
      (delete-directory tmp-dir t))))

(ert-deftest herdr-core-test-events-filter-debounce ()
  "Verify `herdr-core--events-filter' coalesces event bursts into one timer."
  (let ((herdr-core--events-partial "")
        (herdr-core--events-refresh-timer nil)
        (schedule-calls 0)
        (flush-calls 0))
    (unwind-protect
        (cl-letf (((symbol-function 'herdr-core--schedule-events-refresh)
                   (lambda () (setq schedule-calls (1+ schedule-calls))))
                  ((symbol-function 'herdr-core--flush-events-refresh)
                   (lambda () (setq flush-calls (1+ flush-calls)))))
          (herdr-core--events-filter nil "{\"event\":\"a\"}\n{\"event\":\"b\"}\n{\"event\":\"c\"}\n")
          (should (= schedule-calls 1))
          (should (= flush-calls 0)))
      (when (timerp herdr-core--events-refresh-timer)
        (cancel-timer herdr-core--events-refresh-timer)))))

(ert-deftest herdr-core-test-prompt-open-no-terminal ()
  "Verify `herdr-core-prompt-open' errors before creating `*herdr-core-prompt*'."
  (when (get-buffer "*herdr-core-prompt*")
    (kill-buffer "*herdr-core-prompt*"))
  (cl-letf (((symbol-function 'herdr-core--prompt-target-terminal)
             (lambda (&optional _prompt) nil)))
    (should-error (herdr-core-prompt-open) :type 'user-error)
    (should (null (get-buffer "*herdr-core-prompt*")))))

(ert-deftest herdr-core-test-resurrect-counts-restored ()
  "Verify `herdr-core-resurrect' skips live sessions and counts restored ones."
  (let* ((tmp-dir (make-temp-file "hc-resurrect-test-" t))
         (herdr-core-sessions-file (expand-file-name "sessions.json" tmp-dir))
         (run-calls nil))
    (unwind-protect
        (progn
          (with-temp-file herdr-core-sessions-file
            (insert (json-encode
                     '((version . 1)
                       (sessions . [((address . "t1")
                                     (project . "projA")
                                     (cwd . "/tmp")
                                     (app . "agy")
                                     (session_id . "11111111-1111-1111-1111-111111111111"))
                                    ((address . "t2")
                                     (project . "projB")
                                     (cwd . "/tmp")
                                     (app . "agy")
                                     (session_id . "22222222-2222-2222-2222-222222222222"))])))))
          (cl-letf (((symbol-function 'herdr-core-terminal-list)
                     (lambda (&optional _)
                       '(((address . "t1")
                          (state . "live")
                          (labels . ((agy_session . "11111111-1111-1111-1111-111111111111")))))))
                    ((symbol-function 'herdr-core-terminal-get)
                     (lambda (_addr)
                       '((address . "t1")
                         (labels . ((agy_session . "11111111-1111-1111-1111-111111111111"))))))
                    ((symbol-function 'herdr-core--run-cli)
                     (lambda (args)
                       (push args run-calls)
                       (when (member "--json" args)
                         '((address . "t3")))))
                    ((symbol-function 'herdr-core-sidebar-refresh) #'ignore))
            (herdr-core-resurrect)
            (should (= (length run-calls) 1))
            (should (member "--json" (car run-calls)))
            (should (member "22222222-2222-2222-2222-222222222222" (car run-calls)))))
      (delete-directory tmp-dir t))))

(ert-deftest herdr-core-test-send-to-terminal-requires-buffer-without-execute ()
  "Verify `herdr-core--send-to-terminal' refuses to execute when `execute-p' is nil."
  (cl-letf (((symbol-function 'herdr-core--find-terminal-buffer) (lambda (_) nil)))
    (should-error (herdr-core--send-to-terminal "t1" "hello" nil) :type 'user-error)))

(ert-deftest herdr-core-test-agy-short-id-and-path-traversal ()
  "Verify short session IDs don't error and path traversal is rejected."
  (should (equal (herdr-core-agy--short-id "abc") "abc"))
  (should (equal (herdr-core-agy--short-id "") "?"))
  (should (equal (herdr-core-agy--short-id nil) "?"))
  (should (equal (herdr-core-agy--short-id "1234567890") "12345678"))
  (should (null (herdr-core-agy-get-artifacts "../etc")))
  (should (null (herdr-core-agy-get-artifacts "foo/bar"))))

(ert-deftest herdr-core-test-agy-search-artifacts-missing-consult ()
  "Verify `herdr-core-agy-search-artifacts' errors cleanly without `consult-ripgrep'."
  (cl-letf (((symbol-function 'fboundp)
             (lambda (sym) (not (eq sym 'consult-ripgrep)))))
    (should-error (herdr-core-agy-search-artifacts) :type 'user-error)))

(ert-deftest herdr-core-test-sidebar-renders-git-branch ()
  "Verify `*herdr-core-sidebar*' renders each terminal's Git branch when enabled."
  (let ((terms '(((address . "t1")
                  (name . "dev")
                  (agent . "agy")
                  (cwd . "/tmp/my-repo")
                  (state . "live")
                  (status . "idle")
                  (labels . ((project . "my-repo")
                             (role . "developer"))))))
        (herdr-core-sidebar-show-branch t)
        (herdr-core--focused-terminal-id "t1"))
    (cl-letf (((symbol-function 'herdr-core-agy-get-terminal-title) (lambda (_term) nil))
              ((symbol-function 'herdr-core--git-branch)
               (lambda (dir) (when (string= dir "/tmp/my-repo") "feat/sidebar-branch"))))
      (with-temp-buffer
        (herdr-core-sidebar-mode)
        (herdr-core--render-sidebar-buffer (current-buffer) terms)
        (let ((content (buffer-string)))
          (should (string-match-p "⎇ feat/sidebar-branch" content))
          (goto-char (point-min))
          (search-forward "feat/sidebar-branch")
          (should (equal (get-text-property (point) 'herdr-core-address) "t1")))))))

(ert-deftest herdr-core-test-honoria-candidate-formatting-and-args ()
  "Verify `herdr-core-honoria' formats issue/PR candidates, resolves defaults, and builds args."
  (let* ((iss '((number . 42)
                (title . "Fix token refresh")
                (labels . [((name . "bug")) ((name . "auth"))])))
         (pr '((number . 101)
               (title . "Add rate limit")
               (headRefName . "feat/rate-limit")))
         (services `[((name . "factotum") (path . "/tmp/ws/factotum"))
                     ((name . "brinkley") (path . "/tmp/ws/factotum/brinkley"))
                     ((name . "tollbooth") (path . "/tmp/ws/tollbooth"))]))
    (should (equal (herdr-core-honoria--format-issue-candidate iss)
                   '("#42 Fix token refresh [bug, auth]" . 42)))
    (should (equal (herdr-core-honoria--format-pr-candidate pr)
                   '("#101 Add rate limit (feat/rate-limit)" . 101)))
    (should (equal (herdr-core-honoria--build-args '("plan-issue" "factotum" "42"))
                   '("herdr" "plan-issue" "factotum" "42" "--emacs")))
    (let ((default-directory "/tmp/ws/factotum/lib"))
      (cl-letf (((symbol-function 'herdr-core--get-active-terminal-id) (lambda () nil))
                ((symbol-function 'herdr-core--project-root) (lambda () nil)))
        (should (equal (herdr-core-honoria--default-service (append services nil))
                       "factotum"))))
    ;; Longest path prefix wins (brinkley inside factotum)
    (let ((default-directory "/tmp/ws/factotum/brinkley/cmd"))
      (cl-letf (((symbol-function 'herdr-core--get-active-terminal-id) (lambda () nil))
                ((symbol-function 'herdr-core--project-root) (lambda () nil)))
        (should (equal (herdr-core-honoria--default-service (append services nil))
                       "brinkley"))))
    (cl-letf (((symbol-function 'transient-args) (lambda (_prefix) '("--new"))))
      (should (herdr-core-honoria--force-new-p nil)))
    (cl-letf (((symbol-function 'transient-args) (lambda (_prefix) nil)))
      (should-not (herdr-core-honoria--force-new-p nil))
      (should (herdr-core-honoria--force-new-p t)))))

(ert-deftest herdr-core-test-honoria-gating-when-unavailable ()
  "Verify Honoria keybindings and availability are suppressed when `honoria' is absent."
  (let ((herdr-core-honoria-executable "")
        (orig-map (copy-keymap herdr-core-mode-map)))
    (unwind-protect
        (progn
          (should-not (herdr-core-honoria-available-p))
          (herdr-core-honoria-setup)
          (should-not (lookup-key herdr-core-mode-map (kbd "C-c H P")))
          (should-not (lookup-key herdr-core-mode-map (kbd "C-c H W")))
          (should-not (lookup-key herdr-core-mode-map (kbd "C-c H F")))
          (should-error (herdr-core-honoria--ensure-executable) :type 'user-error))
      (setq herdr-core-mode-map orig-map)))
  ;; When explicitly pointing at a real executable (e.g. /bin/sh), integration activates
  (let ((herdr-core-honoria-executable "/bin/sh")
        (orig-map (copy-keymap herdr-core-mode-map)))
    (unwind-protect
        (progn
          (should (herdr-core-honoria-available-p))
          (herdr-core-honoria-setup)
          (should (eq (lookup-key herdr-core-mode-map (kbd "C-c H P")) #'herdr-core-plan-issue))
          (should (eq (lookup-key herdr-core-mode-map (kbd "C-c H W")) #'herdr-core-review-pr))
          (should (eq (lookup-key herdr-core-mode-map (kbd "C-c H F")) #'herdr-core-remedy-pr)))
      (setq herdr-core-mode-map orig-map))))

(ert-deftest herdr-core-test-terminal-split-passthrough-and-page-keys ()
  "Verify `C-x 2'/`C-x 3' pass through to Emacs and `<prior>'/`<next>' forward to ghostel."
  (require 'pixel-scroll)
  ;; Window split keys must not be hijacked in `herdr-core-terminal-mode-map'
  (should-not (lookup-key herdr-core-terminal-mode-map (kbd "C-x 2")))
  (should-not (lookup-key herdr-core-terminal-mode-map (kbd "C-x 3")))
  (with-temp-buffer
    (setq-local herdr-core--buffer-terminal-id "t1")
    (herdr-core--setup-terminal-buffer-keys)
    (let ((pixel-scroll-precision-mode t))
      ;; Even with `pixel-scroll-precision-mode' enabled, Page Up/Down resolve to
      ;; `herdr-core-terminal-send-page-key' via `minor-mode-overriding-map-alist'.
      (should (eq (key-binding (kbd "<prior>")) #'herdr-core-terminal-send-page-key))
      (should (eq (key-binding (kbd "<next>")) #'herdr-core-terminal-send-page-key))
      (should (eq (key-binding (kbd "C-x 2")) #'split-window-below))
      (should (eq (key-binding (kbd "C-x 3")) #'split-window-right)))
    ;; Forwarding invokes `ghostel--send-event' in live terminal mode
    (let ((sent 0)
          (scrolled nil))
      (setq-local ghostel--input-mode 'semi-char)
      (cl-letf (((symbol-function 'ghostel--send-event) (lambda () (cl-incf sent)))
                ((symbol-function 'scroll-down-command) (lambda (&rest _) (setq scrolled 'down)))
                ((symbol-function 'scroll-up-command) (lambda (&rest _) (setq scrolled 'up))))
        (let ((last-command-event 'prior))
          (herdr-core-terminal-send-page-key))
        (let ((last-command-event 'next))
          (herdr-core-terminal-send-page-key))
        (should (= sent 2))
        (should-not scrolled)
        ;; In ghostel copy mode, Page Up/Down scroll Emacs normally
        (setq-local ghostel--input-mode 'copy)
        (let ((last-command-event 'prior))
          (herdr-core-terminal-send-page-key))
        (should (eq scrolled 'down))))))

(ert-deftest herdr-core-test-terminal-ctrl-g-and-prompt-window-reuse ()
  "Verify `C-g' runs `keyboard-quit' in terminal buffers and prompt window is reused."
  (should (eq (lookup-key herdr-core-terminal-mode-map (kbd "C-g")) #'keyboard-quit))
  (with-temp-buffer
    (setq-local herdr-core--buffer-terminal-id "t1")
    (herdr-core--setup-terminal-buffer-keys)
    (should (eq (key-binding (kbd "C-g")) #'keyboard-quit)))
  ;; Re-invoking `herdr-core-prompt-open' when already visible for the same terminal
  ;; should focus the existing window without splitting or clearing typed text.
  (let ((buf (get-buffer-create "*herdr-core-prompt*"))
        (split-called nil))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (erase-buffer)
            (insert "<!-- Target: t1 -->\n\nunsent text")
            (setq-local herdr-core--prompt-target-terminal "t1"))
          (cl-letf (((symbol-function 'herdr-core--prompt-target-terminal) (lambda (&rest _) "t1"))
                    ((symbol-function 'herdr-core--extract-terminal-input) (lambda (_) nil))
                    ((symbol-function 'get-buffer-window)
                     (lambda (b &rest _) (when (eq b buf) (selected-window))))
                    ((symbol-function 'split-window)
                     (lambda (&rest _) (setq split-called t) nil)))
            (herdr-core-prompt-open)
            (should-not split-called)
            (with-current-buffer buf
              (should (string-match-p "unsent text" (buffer-string))))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest herdr-core-test-read-git-head-and-nonblocking-detail-merge ()
  "Verify pure-Elisp `.git/HEAD' parsing (repo & worktree) and non-blocking detail cache."
  (let* ((tmp (make-temp-file "hc-git-head-" t))
         (repo-dir (expand-file-name "repo" tmp))
         (wt-git-dir (expand-file-name "repo/.git/worktrees/pr-42" tmp))
         (wt-dir (expand-file-name "wt" tmp)))
    (unwind-protect
        (progn
          (make-directory (expand-file-name ".git" repo-dir) t)
          (make-directory (expand-file-name "sub" repo-dir) t)
          (with-temp-file (expand-file-name ".git/HEAD" repo-dir)
            (insert "ref: refs/heads/feat/fast-sidebar\n"))
          (should (equal (herdr-core--read-git-head (expand-file-name "sub" repo-dir))
                         "feat/fast-sidebar"))
          ;; Worktree `.git' file with gitdir pointer
          (make-directory wt-git-dir t)
          (make-directory wt-dir t)
          (with-temp-file (expand-file-name ".git" wt-dir)
            (insert (format "gitdir: %s\n" wt-git-dir)))
          (with-temp-file (expand-file-name "HEAD" wt-git-dir)
            (insert "ref: refs/heads/pr/42\n"))
          (should (equal (herdr-core--read-git-head wt-dir) "pr/42"))
          ;; Detached HEAD returns nil
          (with-temp-file (expand-file-name "HEAD" wt-git-dir)
            (insert "0123456789abcdef0123456789abcdef01234567\n"))
          (should (null (herdr-core--read-git-head wt-dir))))
      (delete-directory tmp t)))
  ;; Detail merge overlays live `hc ls' status over cached `hc get' labels without sync CLI
  (let ((herdr-core--terminal-details-cache (make-hash-table :test #'equal))
        (async-fetched nil)
        (sync-called nil))
    (puthash "t1"
             (cons (float-time)
                   '((address . "t1")
                     (pid . 1234)
                     (status . "idle")
                     (labels . ((project . "factotum") (role . "dev")))))
             herdr-core--terminal-details-cache)
    (cl-letf (((symbol-function 'herdr-core-terminal-get)
               (lambda (_) (setq sync-called t) nil))
              ((symbol-function 'herdr-core--fetch-terminal-detail-async)
               (lambda (addr) (push addr async-fetched))))
      (let ((merged (herdr-core--merge-terminal-detail
                     '((address . "t1") (status . "working") (state . "live")))))
        (should-not sync-called)
        (should-not async-fetched)
        (should (equal (cdr (assoc 'status merged)) "working"))
        (should (equal (herdr-core--terminal-label merged 'project) "factotum")))
      ;; Uncached terminal triggers async fetch and returns immediately without blocking
      (let ((uncached (herdr-core--merge-terminal-detail
                       '((address . "t9") (status . "idle") (state . "live")))))
        (should-not sync-called)
        (should (equal async-fetched '("t9")))
        (should (equal (cdr (assoc 'address uncached)) "t9"))))))

(ert-deftest herdr-core-test-sidebar-working-terminal-face ()
  "Verify working terminal titles use `herdr-core-sidebar-working-terminal-face'."
  (let ((terms '(((address . "t1")
                  (name . "rev-pr-361")
                  (state . "live")
                  (status . "working")
                  (labels . ((project . "aeris") (role . "review: PR #361"))))
                 ((address . "t2")
                  (name . "dev")
                  (state . "live")
                  (status . "idle")
                  (labels . ((project . "aeris") (role . "dev"))))))
        (herdr-core--focused-terminal-id "t2"))
    (cl-letf (((symbol-function 'herdr-core-agy-get-terminal-title) (lambda (_term) nil))
              ((symbol-function 'herdr-core--git-branch) (lambda (_dir) nil)))
      (with-temp-buffer
        (rename-buffer "*herdr-core-sidebar*" t)
        (herdr-core-sidebar-mode)
        (herdr-core--render-sidebar-buffer (current-buffer) terms)
        (goto-char (point-min))
        (search-forward "review: PR #361")
        (should (eq (get-text-property (match-beginning 0) 'face)
                    'herdr-core-sidebar-working-terminal-face))
        (search-forward "dev (t2)")
        (should (eq (get-text-property (match-beginning 0) 'face)
                    'herdr-core-sidebar-active-terminal-face))
        ;; Moving focus to t1 combines active + working faces and keeps t2 idle
        (setq herdr-core--focused-terminal-id "t1")
        (herdr-core--sidebar-update-focus)
        (goto-char (point-min))
        (search-forward "review: PR #361")
        (should (equal (get-text-property (match-beginning 0) 'face)
                       '(herdr-core-sidebar-active-terminal-face
                         herdr-core-sidebar-working-terminal-face)))
        (search-forward "dev (t2)")
        (should (eq (get-text-property (match-beginning 0) 'face)
                    'herdr-core-sidebar-terminal-face))))))

(provide 'herdr-core-test)
;;; herdr-core-test.el ends here
