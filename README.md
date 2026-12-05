# emacs-os commander

![The emacs-os commander at startup, waiting at its λ prompt](screenshots/commander.png)

Talk to an AI from Emacs's startup screen, the way you talk to a shell.

The emacs-os commander is a comint buffer, like `M-x shell`, whose other end is an AI orchestrator. Type a line, press RET, and the answer comes back like a command's output. The orchestrator can drive the same Emacs you are looking at (through [emacs-os-mcp](https://github.com/emacs-os/emacs-os-mcp)), so "play some music" or "open my mail" happens on your screen while you watch.

> **Built for Workbench.** The commander is designed specifically to work with [Workbench](https://github.com/a-schaefers/workbench), a plugin harness extension for Claude Code and OpenCode that turns them into an orchestrated studio. Every line goes through Workbench's chat API (`wb chat`) to the Workbench session running in this repository. Without Workbench, the commander has nobody to talk to.

## Requirements

- Emacs 30.1 or newer
- [Workbench](https://github.com/a-schaefers/workbench), with its chat running (`wb chat on`, default `http://localhost:8090`)
- `tmux`, for `/start` and the attach command
- Recommended: [emacs-os-mcp](https://github.com/emacs-os/emacs-os-mcp), so the orchestrator can drive your Emacs

## Installation

**Elpaca**

```elisp
(use-package emacs-os-commander
  :ensure (:host github :repo "emacs-os/emacs-os-commander")
  :commands (emacs-os-commander emacs-os-commander-buffer)
  :init
  (setq initial-buffer-choice #'emacs-os-commander-buffer)) ; the startup screen
```

**straight.el**

```elisp
(use-package emacs-os-commander
  :straight (:host github :repo "emacs-os/emacs-os-commander")
  :commands (emacs-os-commander emacs-os-commander-buffer)
  :init
  (setq initial-buffer-choice #'emacs-os-commander-buffer))
```

Leave out the `initial-buffer-choice` line if you would rather open it with `M-x emacs-os-commander`.

To show or hide it with one key from anywhere, bind `emacs-os-commander-toggle`, for example with `:bind ("<f12>" . emacs-os-commander-toggle)`. It shows the commander, hides it again when it is the selected window, and selects it when it is already in another window.

## Setup

The orchestrator runs in this package's own directory: its `CLAUDE.md` tells the session how to answer you. The banner shows that directory (`orchestrator  ...`); with Elpaca it is `~/.emacs.d/elpaca/sources/emacs-os-commander`.

1. Make an agent token scoped to that directory, and save it in `~/.authinfo` in one go (the token is printed once; this keeps it off your screen):

   ```sh
   dir=~/.emacs.d/elpaca/sources/emacs-os-commander   # the directory in the banner
   t=$(wb chat token add emacs-os-commander --repo "$dir" | grep -o 'wba-[A-Za-z0-9_-]*' | head -1) \
     && [ -n "$t" ] \
     && printf 'machine localhost port 8090 login emacs-os-commander password %s\n' "$t" >> ~/.authinfo \
     && echo saved
   ```

   Any auth-source backend works (`~/.authinfo.gpg`, pass, ...): the entry's host and port come from `emacs-os-commander-url`, its login is `emacs-os-commander-token-login`.

2. Start the orchestrator: type `/start` in the commander. It launches `claude /workbench` in a tmux session in that directory.

That's it. The header line shows a green light when the orchestrator listens.

## Usage

Type a request and press RET. Lines starting with `/` are the commander's own:

| Command | Does |
|---------|------|
| `/help` | List these commands |
| `/status` | Check whether the orchestrator listens |
| `/start` | Launch the orchestrator in tmux |
| `/cancel` | Stop waiting for replies (the orchestrator keeps working; `C-c C-c` stops it) |
| `/model NAME` | Set the orchestrator's model from its next turn; `/model` alone picks one with completion |
| `/effort LEVEL` | Set its effort (`low`, `medium`, `high`, `xhigh`, `max`); `/effort` alone picks one |
| `/away` | Tell Workbench you are away from the computer: its questions and notices go to your phone |
| `/back` | Tell Workbench you are back at the computer |
| `/clear` | Clear the buffer |

`M-p` / `M-n` walk the input history, which is kept between sessions.

`/model` and `/effort` go to Workbench's chat (`GET` and `POST /api/v1/driver`, the same as `wb driver --model REF --effort LEVEL`), which applies them from the orchestrator's next turn, even while one runs. Typed alone, they open a minibuffer with completion: the model list holds the current model, those set before in this directory and the ones in `~/.config/workbench/driver-models.json`, and any other name the driver knows works too; the effort levels are the current model's. `M-x emacs-os-commander-set-model` and `M-x emacs-os-commander-set-effort` do the same from anywhere. The header line shows the model and effort in force. With a Workbench from before this, they say so and change nothing.

`C-c C-c` interrupts the orchestrator: Workbench's chat ends the turn it is running (`POST /api/v1/interrupt`, the same as `wb chat interrupt`), and the commander stops waiting. While a reply is pending, Escape does the same in a graphical frame; otherwise Escape stays Emacs's ESC prefix. With a Workbench from before the interrupt, `C-c C-c` only stops waiting and says so.

`/away` and `/back` tell Workbench where you are (`POST /api/v1/away` with `{"away": true}` or `{"away": false}`): while you are away, the orchestrator's questions and notices go to your phone; back, they stay at the computer. `M-x emacs-os-commander-away` and `M-x emacs-os-commander-back` do the same from anywhere, and the header line says `away` while you are. Only you may say where you are, so they need the optional delegate token (next paragraph); without it they say how to make one. Nothing else the commander does moves you: your lines go with the agent token, which never marks you away or back. Typing in the orchestrator's terminal brings you back too, which the header learns at the next `/away` or `/back`. A Workbench without the route says so and changes nothing (today's `POST /api/active` marks only another device's page away, never a client on this machine).

The delegate token is a second line in `~/.authinfo` with the login `emacs-os-commander-as-user` (`emacs-os-commander-user-token-login`), made with `wb server token add emacs-os-commander-as-user --as-user`. It speaks as you, so the commander uses it only for what Workbench keeps from agent tokens.

The header line follows Workbench's event stream: a green light and the orchestrator's model when it listens, a spinner while it works, and, at the right end, the parachute: the `tmux attach -t emacs-os-commander` command that puts you in the orchestrator's session itself, to watch it or answer a question it is stuck on.

## Options

| Variable | Default | Description |
|----------|---------|-------------|
| `emacs-os-commander-url` | `"http://localhost:8090"` | Workbench's chat API |
| `emacs-os-commander-token-login` | `"emacs-os-commander"` | Login of the token's auth-source entry |
| `emacs-os-commander-user-token-login` | `"emacs-os-commander-as-user"` | Login of the optional delegate token's entry (`/away`, `/back`) |
| `emacs-os-commander-directory` | this package's directory | Where the orchestrator runs; the token is scoped to it |
| `emacs-os-commander-orchestrator-command` | `("claude" "--model" "sonnet" "--effort" "medium" "/workbench")` | What `/start` runs |
| `emacs-os-commander-tmux-session` | `"emacs-os-commander"` | The orchestrator's tmux session |
| `emacs-os-commander-buffer-name` | `"*emacs-os commander*"` | The buffer's name |
| `emacs-os-commander-prompt` | `"λ "` | The prompt |
| `emacs-os-commander-history-file` | `~/.emacs.d/emacs-os-commander-history` | Input history, or `nil` for none |
| `emacs-os-commander-wait-timeout` | `300` | Seconds one long poll for replies may last |
| `emacs-os-commander-retry-delay` | `5` | Seconds between tries when nobody listens |

## How it works

Each line is a `POST` to Workbench's chat API with the agent token. Workbench hands it to the session working in the token's project as a prompt (`[agent emacs-os-commander] ...`); that session does the work and answers with `wb chat reply`, and the commander prints the reply. Replies arrive through long polls, and the header line through one long-lived event stream, so nothing polls on a timer. The orchestrator's instructions live in this repository's `CLAUDE.md`: edit it to change how it answers.

## License

GPL-3.0-or-later.
