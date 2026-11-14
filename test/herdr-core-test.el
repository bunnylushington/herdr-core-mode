;;; herdr-core-test.el --- ERT tests for herdr-core-mode -*- lexical-binding: t; -*-

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'herdr-core)
(require 'herdr-core-agy)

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
  (let ((herdr-core--focused-terminal-id "t1"))
    (cl-letf (((symbol-function 'herdr-core-terminal-list)
               (lambda (&rest _)
                 '(((address . "t1")
                    (state . "live")
                    (status . "working")
                    (labels . ((project . ".emacs.d"))))
                   ((address . "t2")
                    (state . "live")
                    (status . "idle")
                    (labels . ((project . "tollbooth")))))))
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

(provide 'herdr-core-test)
;;; herdr-core-test.el ends here
