# codex-sidebar

A project and recent-chat sidebar for Codex CLI conversations in Emacs with Ghostel or vterm.
The sidebar shows Pinned, Recents and Projects. It uses the Codex app’s
project names and order when the local server supplies them.

Thread history stays in Codex's local store. A background client connects to Codex's
shared app-server daemon over its local WebSocket proxy. It reads metadata and
tracks threads started by a normal `codex` terminal. Saved threads reopen with
`codex resume` in the selected terminal. No separate inference client, copied
transcripts, SQLite scraping, or API key is needed beyond normal Codex CLI login.

## Requirements

- Emacs 29.1 or newer and Projectile 2.8 or newer.
- For interactive threads, install vterm (the default) or Ghostel with
  `ghostel-exec` (tested with 0.69.0) and its native module. The sidebar
  loads the selected backend only when it needs to start a terminal.
- Codex CLI on Emacs's `exec-path`, signed in using your normal setup.
- The app-server methods `thread/list`, `thread/loaded/list`, `thread/name/set`, and
  `thread/archive`. The optional experimental `project/list` API provides the
  project catalog. Tested with Codex CLI 0.180.0.

## Install

Put this checkout on `load-path` and bind the entry point:

```elisp
(use-package codex-sidebar
  :load-path "~/Git/github.com/ralt/codex-sidebar"
  :commands codex-sidebar-open
  :bind ("C-x c" . codex-sidebar-open))
```

`M-x codex-sidebar-open` opens the sidebar on the left. Press `p` to browse a
project, or `n` to choose where a new thread should start. Inside a project,
`n` uses that project and asks which folder to use if it has several. Selecting
a live thread reuses its buffer; selecting a closed thread resumes its saved ID in a
new terminal. Buffers are identified by thread ID, so multiple conversations in one
project are independent.

Opening a new, resumed, or already running thread automatically adds its enclosing
Git repository to Projectile, so it appears in your project switcher even if you
never open a file. Ordinary directories are left alone; Git worktrees are supported.

## Doom Emacs and Ghostel

[Ghostel](https://github.com/dakra/ghostel) runs Codex in a terminal powered
by Ghostty's `libghostty-vt`. It launches the program directly with separate
arguments. After checking out this package, add these declarations to
`packages.el` and adjust the checkout path.

```elisp
(package! codex-sidebar
  :recipe (:local-repo "~/src/codex-sidebar" :files ("codex-sidebar.el")))
(package! ghostel)
(package! evil-ghostel)
```

Add the following to `config.el`, then run `doom sync` and restart Emacs.
If you already enable `evil-ghostel-mode`, keep your existing hook.

```elisp
(use-package! evil-ghostel
  :after (ghostel evil)
  :hook (ghostel-mode . evil-ghostel-mode))

(use-package! codex-sidebar
  :commands (codex-sidebar-toggle codex-sidebar-open codex-sidebar-search)
  :init
  (map! :leader
        :desc "Codex threads"     "o C" #'codex-sidebar-toggle
        :desc "Find Codex thread" "o /" #'codex-sidebar-search)
  :config
  (setq codex-sidebar-terminal-backend 'ghostel
        codex-sidebar-state-file (expand-file-name "codex-sidebar-state.eld" doom-data-dir))
  (add-hook 'codex-sidebar-mode-hook #'hl-line-mode))
```

Use `SPC o C` to focus the sidebar or hide it when focused. From a thread
it selects that thread. Use `SPC o /` for the thread picker from any project,
including before you first open the sidebar. The picker uses Emacs completion
and works with Vertico and Orderless. It shows full IDs only for duplicate
titles in the same directory. Invoke `codex-sidebar-search` with a prefix
argument to include every ID.

In a Ghostel terminal, `evil-ghostel` controls Escape. By default, full-screen
terminal applications can receive Escape directly. For Escape to enter normal
state in Codex only, add this hook. Press `i` to resume typing. `C-c C-r`
toggles routing in the current terminal.

```elisp
(add-hook 'codex-sidebar-terminal-hook
          (lambda ()
            (when (and (derived-mode-p 'ghostel-mode)
                       (bound-and-true-p evil-ghostel-mode))
              (evil-ghostel-toggle-send-escape 3))))
```

No Doom or Evil package is required to use Ghostel. In plain Emacs, set
`(setq codex-sidebar-terminal-backend 'ghostel)` before opening a thread.

## Working in a thread

Click a tab above the terminal to switch between running threads. The active
tab has a ▸ marker. Hover over a short title for the full title and directory.
Tabs stay in opening order across projects. Closing the terminal removes its
tab and leaves saved history available in the sidebar.

| Keys in a thread | Action |
|---|---|
| `Tab` | Focus the sidebar on this thread, revealing it if needed |
| `C-c Tab` | Forward Tab to the Codex CLI for completion |
| `C-[` / `C-]` | Previous / next thread in Evil normal and insert states |
| `C-c 1` through `C-c 9` | Jump to a numbered thread |
| `C-c ]` / `C-c [` | Next / previous thread, wrapping at the ends |
| `gt` / `gT` in Evil normal state | Next / previous thread |
| `C-y` / `C-e` in Evil normal or insert state | Scroll one line toward older / newer messages |
| `C-u` / `C-d` in Evil normal or insert state | Scroll half a window toward older / newer messages |
| `C-c C-v` | Paste an image or files copied in Finder |
| `C-c C-f` | Pick a local image or file by name |

Direct `C-[` requires graphical Emacs with Evil's Escape decoding active
(`evil-intercept-esc` set to `always` before Evil starts, as in Doom).
Physical Escape keeps its existing behavior. Use `C-c [` on text terminals.

The scroll keys send wheel events to the full-screen Codex CLI, which owns
the transcript. They take precedence over the prompt's editing shortcuts
in both Evil states. With `--no-alt-screen` they scroll Emacs history.
These bindings apply in buffers with `codex-sidebar-terminal-mode` enabled.

Use the attachment shortcuts at the Codex prompt. On macOS, `C-c C-v` uses
the system pasteboard to identify Finder file URLs or a clipboard image.
For a screenshot, it forwards the CLI's image-paste shortcut. For image
files, look for an image marker in the draft. Other files appear as quoted
local paths that Codex can read subject to its permissions. Check the draft
before pressing Enter. Ordinary text uses your usual paste command.

## Choosing a project

Press `p` for a searchable list of Codex projects, folders from history and
Projectile folders. Select **Open folder…** for any other local directory.
An explicitly added folder stays in Emacs. Browsing never creates, renames or
reorders projects in the Codex app. Project membership follows the server's
assignment when available and otherwise uses the closest enclosing project
folder. Existing threads always resume in their original working directory.

## Sidebar keys

With Evil loaded, the sidebar uses motion state. These bindings are local to
the sidebar and leave your leader keys available.

| Key | Action |
|---|---|
| Enter / click | Open a thread, toggle a group or activate the selected action |
| TAB | Fold or expand a section or project |
| Shift-Tab | Return to the originating panel without closing the sidebar |
| n | Start in the highlighted project, or choose one from elsewhere |
| p | Choose a project or open a local folder |
| s | Toggle priority and recent order |
| `j` / `k` (Evil) | Next / previous selectable row, skipping headings and help |
| `h` / `l` (Evil) | Go to parent or fold / expand or open |
| `gg` / `G` (Evil) | First / last selectable row |
| `gr` (Evil) or `g` (plain Emacs) | Refresh history / reconnect after an error |
| / | Search saved threads using Emacs completion |
| r | Rename thread |
| a | Archive thread, with confirmation; close its terminal first |
| q | Hide sidebar |

Priority puts requests for input or approval and errors first, then unread
results, working threads and idle threads. Newer activity wins within each group.
Recent order uses time alone. The sidebar remembers sorting and folds.

| Mark | Meaning |
|---|---|
| `!` | Approval, reply or error needing attention |
| `◆` | Unread result reported by Codex |
| `●` | Active work, with the thread's configured model if available |
| `○` | Idle thread with a running Emacs terminal |
| `·` | Other saved thread |

Hover over a title for the full name, working directory, model and status.
The model comes from thread metadata and can differ from the model serving
a particular turn. Normal Codex permissions, approvals, model settings, and
authentication remain in the terminal. Exiting Codex automatically kills its
terminal buffer. Closing a terminal preserves history.
Empty tabs stay visible while their terminal is running and disappear when it
closes. Codex indexes/persists a new
conversation after its first user message. No prompt is sent by New Thread itself.

If Codex is waiting for a folder trust decision, the project can show a
pending new thread. Reopen that row to review the CLI prompt before starting
another thread in the same directory.

The sidebar responds to status notifications and checks for activity in
other clients every five seconds while visible. Refresh manually with `gr`
in Evil or `g` in plain Emacs. The default history limit is 500 threads.

## Notifications

To receive completion, approval, input and error notifications for open
threads, set `(setq codex-sidebar-notify-function #'codex-sidebar-notify)`.
The built-in notifier uses the Emacs echo area and also requests a desktop
banner on macOS. It includes only the tab number and event type. System
permissions and Focus affect banner visibility. Enabling notifications keeps
periodic metadata checks active while a terminal is open, even when the
sidebar is hidden.

## Configuration

- `codex-sidebar-terminal-backend` selects `vterm` or `ghostel` for new
  terminals. Changing it keeps live threads on their existing backend.
- `codex-sidebar-terminal-hook` runs once per terminal, after setting
  `codex-sidebar-thread-id` and `codex-sidebar-project-root`. Terminal
  escape sequences that invoke Emacs commands or set the clipboard are
  disabled locally in Codex buffers.
- `codex-sidebar-executable`: CLI name or absolute executable path.
- `codex-sidebar-cli-arguments`: extra arguments passed to interactive Codex.
- `codex-sidebar-remote-endpoint`: shared server endpoint (default `unix://`).
- `codex-sidebar-width`: sidebar columns (default 42).
- `codex-sidebar-history-limit` and `codex-sidebar-recent-count`: history size.
- `codex-sidebar-project-chat-count` sets the number of threads shown before
  **Show more** in each project. The default is six.
- `codex-sidebar-refresh-interval` sets the interval for visible history checks.
  Set it to zero to disable periodic checks.
- `codex-sidebar-request-timeout`: metadata RPC deadline.
- `codex-sidebar-project-open-hook`: functions called with the thread directory
  after opening a thread. Defaults to `codex-sidebar-register-project`; set it to
  `nil` to disable automatic Projectile registration.
- `codex-sidebar-state-file`: project/group state, defaulting to
  `~/.emacs.d/codex-sidebar-state.eld`. It does not contain transcripts or tokens.
- `codex-sidebar-server-arguments`: metadata server invocation, if your CLI
  requires a different transport setup.

Servers without a project catalog fall back to local folders from history.
The local app-server list excludes threads stored on separate SSH hosts.
Deleted project directories cannot be resumed until restored. TRAMP projects are
not currently supported. Use the same `CODEX_HOME` environment in the app-server
and terminal to see the same saved threads.

Errors appear in the sidebar. Server stderr is available in
`*Codex sidebar server log*`. Requests are asynchronous and have deadlines;
failure does not erase the last successfully loaded thread list.

## Development

```sh
make check
```

This byte-compiles with warnings as errors and runs ERT regression checks. The
tests use temporary directories and do not send prompts to a model. Install
both terminal packages with their native modules, Evil, and the Codex CLI
to run all integration tests. Tests for missing optional packages are skipped. App-server documentation:
https://learn.chatgpt.com/docs/app-server
