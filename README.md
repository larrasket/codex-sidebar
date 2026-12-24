# codex-sidebar

A project and recent-chat sidebar for Codex CLI conversations in Emacs with Ghostel or vterm.
Projectile selects the current repository; outside a project, the current
directory becomes a temporary project named after that directory.

Chat history stays in Codex's local store. A background client connects to Codex's
shared app-server daemon over its local WebSocket proxy. It reads metadata and
tracks chats started by a normal `codex` terminal. Saved chats reopen with
`codex resume` in the selected terminal. No separate inference client, copied
transcripts, SQLite scraping, or API key is needed beyond normal Codex CLI login.

## Requirements

- Emacs 29.1 or newer and Projectile 2.8 or newer.
- For interactive chats, install vterm (the default) or Ghostel with
  `ghostel-exec` (tested with 0.69.0) and its native module. The sidebar
  loads the selected backend only when it needs to start a terminal.
- Codex CLI on Emacs's `exec-path`, signed in using your normal setup.
- The app-server methods `thread/list`, `thread/loaded/list`, `thread/name/set`, and
  `thread/archive`. Tested with Codex CLI 0.180.0.

## Install

Put this checkout on `load-path` and bind the entry point:

```elisp
(use-package codex-sidebar
  :load-path "~/Git/github.com/ralt/codex-sidebar"
  :commands codex-sidebar-open
  :bind ("C-x c" . codex-sidebar-open))
```

`M-x codex-sidebar-open` selects the current Projectile repository and opens its
group on the left. Press `n` for a new chat or Enter on an existing one. Selecting
a live chat reuses its buffer; selecting a closed chat resumes its saved ID in a
new terminal. Buffers are identified by chat ID, so multiple conversations in one
project are independent.

Opening a new, resumed, or already running chat automatically adds its enclosing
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
        :desc "Codex chats"     "o C" #'codex-sidebar-toggle
        :desc "Find Codex chat" "o /" #'codex-sidebar-search)
  :config
  (setq codex-sidebar-terminal-backend 'ghostel
        codex-sidebar-state-file (expand-file-name "codex-sidebar-state.eld" doom-data-dir))
  (add-hook 'codex-sidebar-mode-hook #'hl-line-mode))
```

Use `SPC o C` to focus the sidebar or hide it when focused. From a chat
it selects that thread. Use `SPC o /` for the chat picker from any project,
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
`(setq codex-sidebar-terminal-backend 'ghostel)` before opening a chat.

## Working in a chat

Click a tab above the terminal to switch between running chats. The active
tab has a ▸ marker. Hover over a short title for the full title and directory.
Tabs stay in opening order across projects. Closing the terminal removes its
tab and leaves saved history available in the sidebar.

| Keys in a chat | Action |
|---|---|
| `C-c 1` through `C-c 9` | Jump to a numbered chat |
| `C-c ]` / `C-c [` | Next / previous chat, wrapping at the ends |
| `gt` / `gT` in Evil normal state | Next / previous chat |
| `C-y` / `C-e` in Evil normal or insert state | Scroll one line toward older / newer messages |
| `C-u` / `C-d` in Evil normal or insert state | Scroll half a window toward older / newer messages |
| `C-c C-v` | Paste an image or files copied in Finder |
| `C-c C-f` | Pick a local image or file by name |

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

## Sidebar keys

With Evil loaded, the sidebar uses motion state. These bindings are local to
the sidebar and leave your leader keys available.

| Key | Action |
|---|---|
| Enter / click | Select project or open/resume chat |
| TAB | Expand/collapse project |
| n | New chat in selected project |
| p | Select a Projectile project or enter another directory |
| `j` / `k` (Evil) | Next / previous selectable row, skipping headings and help |
| `h` / `l` (Evil) | Go to parent or fold / expand or open |
| `gg` / `G` (Evil) | First / last selectable row |
| `gr` (Evil) or `g` (plain Emacs) | Refresh history / reconnect after an error |
| / | Search saved chats using Emacs completion |
| r | Rename chat |
| a | Archive chat, with confirmation; close its terminal first |
| q | Hide sidebar |

`●` means an Emacs terminal for this chat is still running, not necessarily that
the model is working. Normal Codex permissions, approvals, model settings, and
authentication remain in the terminal. Exiting Codex automatically kills its
terminal buffer. Closing a terminal preserves history.
Empty tabs stay visible while their terminal is running and disappear when it
closes. Codex indexes/persists a new
conversation after its first user message. No prompt is sent by New Chat itself.

If Codex is waiting for a folder trust decision, the project can show a
pending new chat. Reopen that row to review the CLI prompt before starting
another chat in the same directory.

History refreshes on opening/focusing the sidebar, terminal exit, applicable
metadata events, or `g`; there is no repeating polling timer. Titles/status from
another client may need a refresh. The default history limit is 500 chats.

## Configuration

- `codex-sidebar-terminal-backend` selects `vterm` or `ghostel` for new
  terminals. Changing it keeps live chats on their existing backend.
- `codex-sidebar-terminal-hook` runs once per terminal, after setting
  `codex-sidebar-thread-id` and `codex-sidebar-project-root`. Terminal
  escape sequences that invoke Emacs commands or set the clipboard are
  disabled locally in Codex buffers.
- `codex-sidebar-executable`: CLI name or absolute executable path.
- `codex-sidebar-cli-arguments`: extra arguments passed to interactive Codex.
- `codex-sidebar-remote-endpoint`: shared server endpoint (default `unix://`).
- `codex-sidebar-width`: sidebar columns (default 42).
- `codex-sidebar-history-limit` and `codex-sidebar-recent-count`: history size.
- `codex-sidebar-request-timeout`: metadata RPC deadline.
- `codex-sidebar-project-open-hook`: functions called with the chat directory
  after opening a chat. Defaults to `codex-sidebar-register-project`; set it to
  `nil` to disable automatic Projectile registration.
- `codex-sidebar-state-file`: project/group state, defaulting to
  `~/.emacs.d/codex-sidebar-state.eld`. It does not contain transcripts or tokens.
- `codex-sidebar-server-arguments`: metadata server invocation, if your CLI
  requires a different transport setup.

Projects are grouped by canonical directory. Git worktrees remain separate
projects, and identical folder names in different locations stay distinct.
Deleted project directories cannot be resumed until restored. TRAMP projects are
not currently supported. Use the same `CODEX_HOME` environment in the app-server
and terminal to see the same saved chats.

Errors appear in the sidebar. Server stderr is available in
`*Codex sidebar server log*`. Requests are asynchronous and have deadlines;
failure does not erase the last successfully loaded chat list.

## Development

```sh
make check
```

This byte-compiles with warnings as errors and runs ERT regression checks. The
tests use temporary directories and do not send prompts to a model. Install
both terminal packages with their native modules, Evil, and the Codex CLI
to run all integration tests. Tests for missing optional packages are skipped. App-server documentation:
https://learn.chatgpt.com/docs/app-server
