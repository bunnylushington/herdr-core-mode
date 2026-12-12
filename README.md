# herdr-core-mode

Native Emacs client and workspace manager for [`herdr-core`](https://herdr.dev/core/) (`hc`), using Emacs itself as the window, sidebar, prompt, and tab-bar manager on top of [`ghostel`](https://github.com/dakra/ghostel).

## Features

- **Native per-terminal `ghostel` buffers**: Each `hc` terminal attaches in its own `*hc:<project>/<role> (<id>)*` buffer via `hc attach <id>`.
- **Project & Agent Sidebar (`*herdr-core-sidebar*`)**: Side window grouped by project with live status icons, focus indicator, background-activity badge (`⏳`), and session titles.
- **Real-time event stream**: Persistent `hc events --json` process with debounced UI updates and automatic reconnect, plus an optional tab-bar indicator (`herdr-core-tab-bar-indicator-mode`).
- **Multi-line Prompt Buffer (`*herdr-core-prompt*`)**: `markdown-mode` composer with per-terminal auto-saved drafts, prompt history (`M-p`/`M-n`), and automatic extraction/clearing of in-progress TUI input.
- **Review & Handoff**: Git-scoped code review dispatch (`herdr-core-review-changes`) and terminal-to-terminal context handoff (`herdr-core-handoff-to-terminal`).
- **Session Resurrection**: Automatic persistence (`~/.config/herdr-core/emacs-sessions.json`) and one-command restore via `herdr-core-resurrect`.
- **Pluggable Antigravity (`agy`) Backend (`herdr-core-agy.el`)**: Resolves `agy` conversation UUIDs, displays titles/artifact counts, provides `*herdr-core-artifacts*` (`tabulated-list-mode`) and a workspace/global `GEMINI.md` / `AGENTS.md` rule browser.
- **Optional Honoria Workflows (`herdr-core-honoria.el`)**: Automatically enabled when `honoria` is installed (completely hidden otherwise). Adds GitHub issue planning, PR review, PR remediation, automated fresh-context PR / PR-stack polish loops (`honoria herdr polish` / `polish-stack`), and a live-updating native Emacs report viewer (`herdr-core-polish-report-mode` with clickable `file:line` jumps into the PR worktree).

## Requirements

- **Emacs**: 29.1 or newer (`seq` >= 2.24, `transient` >= 0.4.0)
- **CLI**: `hc` (`herdr-core`) installed and in `PATH`
- **Terminal**: [`ghostel`](https://github.com/dakra/ghostel)
- **Optional**:
  - `agy` (Antigravity CLI) for `herdr-core-agy`
  - `honoria` (`honoria herdr`) + `gh` for `herdr-core-honoria` (`herdr-core-plan-issue`, `herdr-core-review-pr`, `herdr-core-remedy-pr`, `herdr-core-polish-pr`, `herdr-core-polish-pr-stack`, `herdr-core-polish-open-report`); automatically hidden when `honoria` is not installed
  - `posframe` for `herdr-core-status-posframe`
  - `markdown-mode` for `*herdr-core-prompt*`
  - `consult` + `rg` for `herdr-core-agy-search-artifacts`

## Installation & Configuration

### Option 1: `use-package` with `straight.el` (GitHub)

```elisp
(use-package herdr-core
  :straight (:host github
             :repo "bunnylushington/herdr-core-mode"
             :files ("herdr-core.el" "herdr-core-agy.el" "herdr-core-honoria.el"))
  :if (executable-find "hc")
  :bind (("H-c" . herdr-core-transient)
         ("H-j" . herdr-core-focus-agent)
         ("H-s" . herdr-core-toggle-sidebar-focus)
         ("H-g" . herdr-core-prompt-open))
  :config
  (when (executable-find "agy")
    (require 'herdr-core-agy))
  (global-herdr-core-mode 1))
```

For local development against a clone, add `:local-repo "~/projects/herdr-core-mode"` inside the `:straight` recipe.

### Option 2: Plain `load-path`

```elisp
(add-to-list 'load-path (expand-file-name "~/projects/herdr-core-mode"))
(when (executable-find "hc")
  (require 'herdr-core)
  (when (executable-find "agy")
    (require 'herdr-core-agy))
  (global-herdr-core-mode 1)
  (global-set-key (kbd "H-c") #'herdr-core-transient)
  (global-set-key (kbd "H-j") #'herdr-core-focus-agent)
  (global-set-key (kbd "H-s") #'herdr-core-toggle-sidebar-focus)
  (global-set-key (kbd "H-g") #'herdr-core-prompt-open))
```

### Key Customizations

| Variable | Default | Description |
| --- | --- | --- |
| `herdr-core-executable` | auto-detected `"hc"` | Path or name of the `hc` CLI executable |
| `herdr-core-use-separate-frame` | `t` | Open Command Center in a dedicated frame |
| `herdr-core-sidebar-width` | `28` | Target width of `*herdr-core-sidebar*` |
| `herdr-core-sidebar-fit-on-focus` | `t` | Auto-resize `*herdr-core-sidebar*` to fit its longest line on focus |
| `herdr-core-sidebar-max-width` | `80` | Max column width when auto-fitting `*herdr-core-sidebar*` |
| `herdr-core-auto-align-on-tab-select` | `nil` | Auto-align project terminal on `tab-bar` switch |
| `herdr-core-prompt-draft-file` | `~/.emacs.d/herdr-core-prompt-draft.md` | Base path for per-terminal prompt drafts |
| `herdr-core-sessions-file` | `~/.config/herdr-core/emacs-sessions.json` | Session persistence path for `herdr-core-resurrect` |
| `herdr-core-resurrect-excluded-apps` | `'("honoria-polish" "honoria-deps")` | `app` labels excluded from persistence and resurrection |
| `herdr-core-honoria-polish-dir` | `~/.cache/honoria/herdr/polish` | Directory scanned by `herdr-core-polish-open-report` for saved `report.md` files |

## Default Keybindings

- **Global (`herdr-core-mode`, prefix `C-c H`)**:
  - `C-c H t` — `herdr-core-toggle`
  - `C-c H f` — `herdr-core-focus-agent`
  - `C-c H c` — `herdr-core-create-space`
  - `C-c H r` — `herdr-core-rename-focused-agent`
  - `C-c H q` / `C-c H ?` — `herdr-core-quick-prompt` / `herdr-core-query-at-point`
  - `C-c H w` / `C-c H >` — `herdr-core-review-changes` / `herdr-core-handoff-to-terminal`
  - `C-c H s` / `C-c H p` — `herdr-core-send-region` / `herdr-core-paste`
  - `C-c H R` — `herdr-core-resurrect`
  - `H-M-c` — `herdr-core-toggle-sidebar-focus`
- **Honoria Workflows (`herdr-core-honoria`, only registered when `honoria` is installed)**:
  - `C-c H P` — `herdr-core-plan-issue` (plan GitHub issue in a worktree)
  - `C-c H W` — `herdr-core-review-pr` (review GitHub PR in a detached worktree)
  - `C-c H F` — `herdr-core-remedy-pr` (fetch unresolved PR notes and remediate)
  - `C-c H L` — `herdr-core-polish-pr` (automated fresh-context PR polish loop in a resident `hc` terminal; `C-u` or transient `-d` for `--no-push`)
  - `C-c H S` — `herdr-core-polish-pr-stack` (bottom-up cascading PR stack polish loop)
  - `C-c H D` — `herdr-core-deps-stack` (stack open Dependabot PRs locally, verify tail with auto-bisect, approve all, and merge bottom-up; `C-u` / `-m` for `--no-merge`, `-M` for `--include-major`)
  - `C-c H O` — `herdr-core-polish-open-report` (open active polish/deps terminal's `report.md` or pick from recent runs in read-only live-updating `markdown-mode` + `compilation-minor-mode` with clickable `file:line` links)
- **Inside `*hc:...*` terminal buffers**:
  - `C-g` — standard Emacs `keyboard-quit` (use `C-q C-g` to send literal `Ctrl+G` to the terminal)
  - `C-c C-p` — `herdr-core-prompt-open`
  - `C-c C-s` / `M-o` / `H-M-c` — `herdr-core-toggle-sidebar-focus`
  - `C-x n` / `C-x p` — next / previous session
  - `C-x k` — kill terminal
  - `C-x 2` / `C-x 3` — standard Emacs window splits (pass through)
  - `<prior>` / `<next>` (Page Up / Page Down) — forwarded directly to `ghostel`/`hc` (overrides global scroll minor modes when live)
- **Inside `*herdr-core-sidebar*`**:
  - `h` / `?` — open sidebar transient menu (`herdr-core-sidebar-transient`); `H` — open main `herdr-core-transient`
  - `RET` / `l` / `SPC` — visit / preview terminal; `m` — open multi-line prompt
  - `n` / `c` / `+` — create space; `r` — rename role; `x` / `d` — kill session at point
  - `k` — identify and delete all inactive sessions (bare shells with no running process, marked with dimmed `○`)
  - `f` / `=` — fit sidebar width to longest line / reset width to default; `g` — refresh
  - `p` / `a` / `A` — browse terminal / project / all artifacts
  - `u` — browse `GEMINI.md` / `AGENTS.md` rules; `R` — resurrect sessions
  - `O` — open polish report for selected terminal or pick from saved runs (when `honoria` is installed)

## Running Tests

```bash
emacs -Q --batch -L . -l test/herdr-core-test.el -f ert-run-tests-batch-and-exit
```
