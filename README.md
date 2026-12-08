# emacs-os commander

![The emacs-os commander at startup, waiting at its λ prompt](screenshots/commander.png)

Talk to an AI from Emacs's startup screen, the way you talk to a shell.

The emacs-os commander is a comint buffer, like `M-x shell`, whose other end is an AI orchestrator. Type a line, press RET, and the answer comes back like a command's output. The orchestrator can drive the same Emacs you are looking at (through [emacs-os-mcp](https://github.com/emacs-os/emacs-os-mcp)), so "play some music" or "open my mail" happens on your screen while you watch.

> **Built for Workbench.** The commander is designed specifically to work with [Workbench](https://github.com/a-schaefers/workbench), a plugin harness extension for Claude Code and OpenCode that turns them into an orchestrated studio. Every line goes through Workbench's chat API (`wb chat`) to the Workbench session running in this repository. Without Workbench, the commander has nobody to talk to.

## Requirements

- Emacs 30.1 or newer
- [Workbench](https://github.com/a-schaefers/workbench), with its chat running (`wb server on`, default `http://localhost:8090`)
- `tmux`, for `/start` and the attach command
- Recommended: [emacs-os-mcp](https://github.com/emacs-os/emacs-os-mcp), so the orchestrator can drive your Emacs

## Installation

**Elpaca**

```elisp
(use-package emacs-os-commander
  :ensure (:host github :repo "emacs-os/emacs-os-commander")
  :commands (emacs-os-commander emacs-os-commander-buffer)
  :bind (("<f12>" . emacs-os-commander-toggle)     ; show or hide it in a window
         ("<f9>" . emacs-os-commander-drop-down))  ; or slide it down, Quake-style
  :init
  (setq initial-buffer-choice #'emacs-os-commander-buffer)) ; the startup screen
```

**straight.el**

```elisp
(use-package emacs-os-commander
  :straight (:host github :repo "emacs-os/emacs-os-commander")
  :commands (emacs-os-commander emacs-os-commander-buffer)
  :bind (("<f12>" . emacs-os-commander-toggle)     ; show or hide it in a window
         ("<f9>" . emacs-os-commander-drop-down))  ; or slide it down, Quake-style
  :init
  (setq initial-buffer-choice #'emacs-os-commander-buffer))
```

Leave out the `initial-buffer-choice` line if you would rather open it with `M-x emacs-os-commander`.

Leave out or change the keys to taste; both commands work from anywhere.

`emacs-os-commander-toggle` (F12 above) shows the commander in a window, hides it again when it is the selected window, and selects it when it is already in another window.

`emacs-os-commander-drop-down` (F9 above) is a Quake-style console: it slides the commander down over the top of the frame (`emacs-os-commander-drop-down-height`, 40% by default) and back up again, with the same rules. On a graphical display it is a child frame laid over your windows, without a mode line, so their layout never changes, and it slides in `emacs-os-commander-drop-down-duration` seconds (0.15; 0 for none); when it goes, the focus goes back where it was. On a text terminal it is a side window across the top. Quake used the backtick key; in Emacs a bare `` ` `` bound to it no longer types a backtick, so pick a modifier (`` C-` ``) or keep a way to type one, such as a command that inserts it with a prefix argument.

## Setup

The orchestrator runs in this package's own directory: its `CLAUDE.md` tells the session how to answer you. The banner shows that directory (`orchestrator  ...`); with Elpaca it is `~/.emacs.d/elpaca/sources/emacs-os-commander`.

1. Make an agent token scoped to that directory, and save it in `~/.authinfo` in one go (the token is printed once; this keeps it off your screen):

   ```sh
   dir=~/.emacs.d/elpaca/sources/emacs-os-commander   # the directory in the banner
   t=$(wb server token add emacs-os-commander --repo "$dir" | grep -o 'wba-[A-Za-z0-9_-]*' | head -1) \
     && [ -n "$t" ] \
     && printf 'machine localhost port 8090 login emacs-os-commander password %s\n' "$t" >> ~/.authinfo \
     && echo saved
   ```

   Any auth-source backend works (`~/.authinfo.gpg`, pass, ...): the entry's host and port come from `emacs-os-commander-url`, its login is `emacs-os-commander-token-login`.

2. Start the orchestrator: type `/start` in the commander. It launches `claude /workbench` in a tmux session in that directory.

That's it. The header line shows a green light when the orchestrator listens.

### Optional delegate token

The agent token is the orchestrator's guest: it sends lines, waits for replies, and sees only its own conversation. A few things are yours alone in Workbench, and the commander does them only with a second token, a delegate's (`wbu-...`), which speaks as you:

- `/answer` (`C-c C-a`): answer the orchestrator's questions and permission prompts
- `/new` and `/resume`: start a conversation, or switch to another one, and talk to it
- `/mode` with a mode that bypasses asking (`bypassPermissions`, `auto`)
- `/away` and `/back`: say whether you are at the computer

Without it, those commands say how to make one, and everything else works as before.

Make it yourself, in your own terminal: Workbench refuses `--as-user` in a model's shell (the orchestrator's, or any agent's), so no AI can make one for you. This saves it under the login `emacs-os-commander-as-user` (the option `emacs-os-commander-user-token-login`) without showing it:

```sh
t=$(wb server token add emacs-os-commander-as-user --as-user | grep -o 'wbu-[A-Za-z0-9_-]*' | head -1) \
  && [ -n "$t" ] \
  && printf 'machine localhost port 8090 login emacs-os-commander-as-user password %s\n' "$t" >> ~/.authinfo \
  && echo saved
```

The web app's Connect page makes one too. The line it needs in `~/.authinfo` is:

```
machine localhost port 8090 login emacs-os-commander-as-user password wbu-...
```

What goes with it counts as yours: Workbench records its messages as your own (`via: "emacs-os-commander-as-user"`), the orchestrator treats them as yours, and an answer to a permission prompt is your yes. Give it only to a client you trust as your own terminal. `wb server token revoke emacs-os-commander-as-user` ends it at once.

The orchestrator drives this same Emacs over emacs-os-mcp, whose tools can answer ordinary prompts. So whatever speaks as you (`/answer`, `/mode` to a bypassing mode, `/away`, `/back`, `/new`, `/resume`, their `M-x` commands, and lines to a picked conversation) is refused while an emacs-os-mcp tool call is driving Emacs, and checked again after each prompt: only you, at the keyboard, do these. That guards the commands, not the token itself (Lisp evaluated in Emacs can read `~/.authinfo`), so the orchestrator's `CLAUDE.md` also forbids it to run them or to read either token. The commander's ordinary lines keep going with the agent token; only the commands above, and the lines sent to a conversation picked with `/new` or `/resume`, use the delegate token.

## Usage

Type a request and press RET. Lines starting with `/` are the commander's own (`/help` lists them in the buffer):

| Command | Does |
|---------|------|
| `/help` | List these commands and the keys |
| `/status` | Check whether the orchestrator listens |
| `/start` | Launch the orchestrator in tmux |
| `/cancel` | Stop waiting for replies (the orchestrator keeps working; `C-c C-c` stops it) |
| `/model NAME` | Set the orchestrator's model from its next turn; `/model` alone picks one with completion |
| `/effort LEVEL` | Set its effort (`low`, `medium`, `high`, `xhigh`, `max`); `/effort` alone picks one |
| `/mode MODE` | Set its permission mode (`default`, `plan`, `acceptEdits`, `bypassPermissions`); `/mode` alone picks one. Delegate token for a mode that bypasses asking |
| `/usage` | Show how full the orchestrator's context is and how close its rate limits are |
| `/compact TEXT` | Compact the orchestrator's context; `TEXT`, if given, says what the summary must keep |
| `/new TEXT` | Start a new conversation in this directory with `TEXT` as its first message; `/new` alone asks for it. Delegate token |
| `/resume ID` | Switch to another of this directory's conversations; `/resume` alone picks one, `/resume current` goes back. A sandboxed one opens in its own buffer. Delegate token |
| `/who` | Say which door this buffer is: the orchestrator (full power, your own unlocked Emacs, local work) or a sandbox (what it is, its replies are untrusted), and which sandboxes are open |
| `/sandbox PROFILE TEXT` | Start a conversation with a sandboxed agent (a profile such as `mail` or `browse`) in a buffer of its own; `TEXT` is its first message. `/sandbox` alone picks a profile and asks. See *Sandboxed conversations*. Delegate token |
| `/answer` | Answer the orchestrator's question or permission prompt. Delegate token |
| `/away` | Tell Workbench you are away from the computer: its questions and notices go to your phone. Delegate token |
| `/back` | Tell Workbench you are back at the computer. Delegate token |
| `/save FILE` | Save the conversation to `FILE`: Org when it ends in `.org`, plain text otherwise; `/save` alone writes a dated `.org` file |
| `/clear` | Clear the buffer |

Keys in the commander:

| Key | Does |
|-----|------|
| `RET` | Send the line |
| `M-p` / `M-n` | Walk the input history, which is kept between sessions |
| `C-c C-c` | Interrupt the orchestrator's turn and stop waiting (in place of comint's `comint-interrupt-subjob`: there is no subjob) |
| `Escape` | The same, while a reply is pending (graphical frames; otherwise it stays the ESC prefix) |
| `C-c C-a` | Answer its question or permission prompt, as `/answer` does (in place of comint's `comint-bol-or-process-mark`; `C-a` still goes to the start of the input) |

From any buffer, with `M-x`:

| Command | Does |
|---------|------|
| `emacs-os-commander-toggle` | Show the commander, or hide it (bind it to a key, say F12) |
| `emacs-os-commander-drop-down` | Slide the commander down over the top of the frame, or away: a Quake-style console (bind it to a key, say F9) |
| `emacs-os-commander-send-region`, `-send-buffer`, `-send-file` | Ask the orchestrator about the region, the buffer or a file |
| `emacs-os-commander-answer` | `/answer` |
| `emacs-os-commander-set-model`, `-set-effort`, `-set-mode` | `/model`, `/effort`, `/mode` |
| `emacs-os-commander-usage`, `-compact` | `/usage`, `/compact` (with `C-u`, asks what to keep) |
| `emacs-os-commander-resume`, `-away`, `-back` | `/resume`, `/away`, `/back` |
| `emacs-os-commander-sandbox`, `-who` | `/sandbox`, `/who` |
| `emacs-os-commander-verify` | Check the setup for sandboxed conversations: one line per check, `ok:` or `missing:` with the fix; returns non-nil when all pass |
| `emacs-os-commander-save-transcript`, `-transcript-buffer` | `/save`, or the transcript as Org in a buffer |
| `emacs-os-commander-show-unseen` | Show the commander and clear the unseen count (also a click on it in the mode line) |
| `emacs-os-commander-start-orchestrator` | `/start` |

These report in the echo area; the slash commands report in the commander.

### The header line

The header line follows Workbench's event stream. From the left: a green light and the orchestrator's driver and model when it listens; the permission mode when it is not `default` (as a warning when it may approve without asking); `away` while you are; `→ TITLE` while a conversation is picked; the context's share (`ctx 62%`, as a warning from `emacs-os-commander-usage-warning-percent`); a spinner with what the orchestrator is doing while a reply is pending; the prompts waiting on you (`? 2 to answer: /answer`); and, at the right end, the parachute: the `tmux attach -t emacs-os-commander` command that puts you in the orchestrator's session itself, to watch it or answer a question it is stuck on. In a narrow window the name shrinks to its mark, the attach command goes, and the rest shortens or goes in turn, so the spinner always shows.

While a reply is pending, the header says what the orchestrator is doing after the spinner, in place of "thinking", cut to fit the window, with how long it has been at it: `waiting on you: a permission for Bash (make test) · 8s` while a dialog waits in its terminal (the listener's `waiting`, when it works in the commander's directory), the conversation's activity (`editing init-ai.el`, `Bash (make test)`; state `waiting` shows as `waiting on you: ...`; a Workbench without it shows "thinking" as before), or the tasks running in a conversation Workbench runs for the commander (`thread_state`). The activity comes as an `activity` event on the event stream at each change, and from one `GET /api/v1/activity` when a send is answered and when the stream reconnects, since a turn already running sends no change until its next step; a conversation picked with `/new` or `/resume` is read with the delegate token. It clears when the turn goes idle, the reply finishes, `/cancel` runs or `C-c C-c` interrupts.

### The commands in detail

Every command that names the orchestrator names the conversation picked with `/new` or `/resume` while there is one, with the delegate token, and this directory's otherwise: the lines you send and their replies, `C-c C-c`, `/model`, `/effort`, `/mode`, `/usage` and `/compact`. A file you attach is stored with the agent token, which Workbench allows, and the send that attaches it goes as any line does. The header's green light stays the listener's: a picked conversation's driver and model show in the help of its `→ TITLE`. A Workbench from before a feature answers that it cannot do it yet, and the commander says so and changes nothing (except `/resume`, which still switches and says it cannot show the conversation's state). A request that names a picked conversation Workbench no longer has says so and points to `/resume`.

`/model` and `/effort` go to Workbench's chat (`GET` and `POST /api/v1/driver`, the same as `wb driver --model REF --effort LEVEL`), which applies them from the orchestrator's next turn, even while one runs. Typed alone, they open a minibuffer with completion: the model list holds the current model, those set before in this directory and the ones in `~/.config/workbench/driver-models.json`, and any other name the driver knows works too; the effort levels are the current model's.

`/mode` sets the orchestrator's permission mode (`GET` and `POST /api/v1/mode`). Typed alone, it picks from the modes the orchestrator's driver has, the current one as the default. Only `default`, `plan`, `acceptEdits`, `dontAsk` and OpenCode's `build` are known to keep asking you; any other mode, such as `bypassPermissions` or `auto` (where a classifier approves), may let the orchestrator act without asking, so the commander asks yes or no first and the header shows it as a warning. Reading the mode and switching among the asking modes take only the agent token; a mode that may act without asking is yours, so it takes the delegate token after the yes. When Workbench says the driver's mode is not settable from here (Claude Code), the commander says so and changes nothing: press Shift+Tab in its terminal.

`/usage` asks how full the orchestrator's context is and how close its rate limits are (`GET /api/v1/usage`), and prints, for example, `Context 62% (124k of 200k) · five_hour 40% (resets 14:00) · seven_day 12%`: each limit named as the host names it (`five_hour`, `seven_day`, a gateway's `spend_limit`), reset times in local time, with the weekday or date when they are not today, and "not reported" for what the chat does not know (limits are not reported off a subscription and on OpenCode). The header line then shows the context's share, kept current by the chat's `usage` event after each turn.

`/compact` asks Workbench's chat to compact the orchestrator's context (`POST /api/v1/compact`), so a long conversation goes on with room to spare. It says `Compacted.` when that is done, `Compacted from the next turn.` when a turn is running and the compaction waits for the next one, and `Nothing to compact.` when there is nothing to shed. `/compact TEXT` sends `TEXT` as the compaction's instructions (what the summary must keep), and `C-u M-x emacs-os-commander-compact` asks for them.

`C-c C-c` interrupts the orchestrator: Workbench's chat ends the turn it is running (`POST /api/v1/interrupt`, the same as `wb chat interrupt`), and the commander stops waiting. While a reply is pending it interrupts the conversation that reply comes from, even after a `/resume` or `/new`; with none pending, the one lines go to. When the conversation's host does not answer in time (`answered: false`), the turn may still stop and its reply says so, so the commander keeps waiting for it; a host whose plugin predates the interrupt always answers that way, so after a `wb update` run `/reload-plugins` in the orchestrator's session (or restart it); when nothing was stopped it says so and keeps waiting too (`/cancel` stops waiting). An answer that comes after its reply did, or after a newer request started, only shows in the echo area. With a Workbench from before the interrupt, `C-c C-c` only stops waiting and says so. `M-x emacs-os-commander-interrupt` and `-cancel` act on the commander's buffer from anywhere.

`/new` starts a fresh conversation in the orchestrator's directory, the web app's New chat (`GET` and `POST /api/v1/thread/new`): Workbench runs it itself, one turn at a time, with no terminal, and the commander prints its replies. The note names the conversation and the command that opens it at your computer; every line you type after that goes to it (`POST /api/v1/send` with its `thread`). New chat must be on in Workbench's Settings (under Web app), and the directory must be a project Workbench knows (one with a live conversation: `/start`). The driver is Workbench's pick unless `emacs-os-commander-new-driver` names one.

`/resume` switches the commander to another orchestrator conversation in its directory (Workbench 2.6.3 and later lists them, in `GET /api/v1/state`'s `threads`, while two or more can take a message, or one runs headless). Typed alone it opens a minibuffer with completion: each conversation by its title, with what it waits on, its driver, and its last words and when, from the chat's recent rows; `current` is the directory's own. `/resume ID` takes a conversation's id or title. Workbench lets an agent token name a conversation only when its own request opened it or you lent it (`wb server token lend`), so listing and talking to the one picked take the delegate token: your lines go there as yours, and the commander says so when you switch. `/resume current` goes back.

`/answer` answers the orchestrator's questions and permission prompts as you, so you need not attach to its terminal. Workbench lists a prompt only while its web app's Settings, under Web app, has *Answer prompts here* on (`wb server answers on`; workbench 2.6.3 or later). With that and the delegate token, the commander follows Workbench's state under the delegate token and notes each new prompt of this directory's conversation once, for example `Permission: Bash rm -rf build -- /answer`, with its whole text; the header line counts the ones open. It never opens the minibuffer by itself. `/answer` reads the open prompts (`GET /api/v1/state`), lets you pick one when there are several, and asks: a permission is allowed once or rejected, with reject first and the default, so a stray `RET` rejects, and the prompt's whole text in a window of its own while you answer when the minibuffer's line cannot hold it (Workbench leaves Always to the terminal, and a prompt too long to show in full can only be rejected from here); a question is first answered or dismissed (dismissing rejects it), then offers its options, several where it takes several (comma between), and your own text where it allows it. The answer goes to `POST /api/v1/ask`; Workbench takes it and passes it on, so the commander says `Allowing once: ...`, `Rejecting: ...` or `Answering ...`, and the prompt leaves the list when Workbench settles it. A prompt answered meanwhile in the terminal, or one a headless conversation already closed, is refused, and the commander says why. Without a delegate token, when the orchestrator waits on you the commander says so once, with the `tmux attach` command to answer in its terminal.

`/away` and `/back` tell Workbench where you are (`POST /api/v1/active` with `{"away": true}` or `{"away": false}`): while you are away, the orchestrator's questions and notices go to your phone; back, they stay at the computer. Only you may say where you are, so they take the delegate token. Nothing else the commander does moves you: your lines go with the agent token, which never marks you away or back. Typing in the orchestrator's terminal brings you back too, which the header learns at the next `/away` or `/back`. A Workbench without it refuses the body (400 `active is {}`), and the commander says it cannot do this yet and changes nothing; the bare `{}` the web app sends only records that a page is in use on this machine, never away.

To ask about something in Emacs, send it with the request from any buffer: `M-x emacs-os-commander-send-region` (the region, with its file name, its line numbers and a fenced block in the major mode's language), `M-x emacs-os-commander-send-buffer` (the whole buffer, unsaved changes included) and `M-x emacs-os-commander-send-file` (any file, images too, attached as it is). Each asks for the request in the minibuffer (`Ask about region: `), shows the commander and sends it as if you had typed it: a short line such as `Explain this  [region foo.el:12-30]` goes in, enters the history and gets its replies like any other. Text whose request would run past `emacs-os-commander-inline-limit` characters, and every file, goes to Workbench's uploads first (`PUT /api/v1/upload/<id>`) and is attached to the send (its `files`); the orchestrator gets the saved file's path. A file over the Workbench's upload limit is refused before anything is sent. Recalled from the history, the short line is sent as text alone, without what it was about.

`/save` writes the conversation shown in the commander to a file, read from the buffer itself (nothing is asked of Workbench). As Org, each request is a heading (`* λ play some music`), its reply follows it (bullets as `-`, code as `~code~`, bold as `*bold*`) and notes are plain lines; any name not ending in `.org` gets the text as shown. The banner, the `/save` line itself and anything typed but not sent are left out. `/save` alone writes `emacs-os-commander-YYYY-MM-DD-HHMM.org` in `emacs-os-commander-transcript-directory` (`~/` by default); a relative `FILE` goes there too, and a directory gets the dated name inside it. An existing file is overwritten only when you say yes. `M-x emacs-os-commander-transcript-buffer` shows the Org text in a buffer without saving it (`C-x C-w` saves it).

While the commander is hidden (say with `emacs-os-commander-toggle` on F12), replies keep coming. Each reply, error, prompt or question the orchestrator waits on you with counts as unseen, and every buffer's mode line shows the count, `◆ 2` (red when an error is among them). Click it, or `M-x emacs-os-commander-show-unseen`, to show the commander; it clears as soon as the commander shows in a window. With `emacs-os-commander-notify` set to `desktop` or `both`, a desktop notification (over D-Bus) says the same, and clicking it shows the commander.

### Sandboxed conversations

Two doors, and the buffer always says which. The orchestrator is the commander's own buffer: full power, with your own unlocked Emacs, for local work. A sandbox is for risky work (your mail, the web): an agent of limited reach, in a sandboxed Emacs apart from yours. `/who` says which door you are in. `/sandbox` alone lists the profiles you can open, each with the one sentence its profile file gives about what it can reach.

`/sandbox mail ...` or `/sandbox browse ...` talks to an agent that Workbench runs in a sandbox with one sandboxed Emacs as its only tool (`mail` holds your mail and has no network; `browse` has the network and holds nothing of yours). Needs a Workbench with profiles (`GET /api/v1/thread/new` lists `profiles`; an older one answers that it cannot yet) and the delegate token: only you start one, and the commander refuses while emacs-os-mcp drives Emacs.

- Each profile has a buffer of its own, `*emacs-os commander: PROFILE*`, with the buffer-local variable `emacs-os-mcp-private` set from the moment it exists, so a recent emacs-os-mcp will not read it out to the orchestrator by accident. That is a soft guard, not a boundary: Lisp evaluated in Emacs reaches every buffer. When this Emacs's emacs-os-mcp does not define the variable, the buffer says so. The commander's own buffer never shows sandboxed text.
- The header says `sandbox: PROFILE`, in a warning face, and it is never dropped in a narrow window. The profile is read from the `profile` field Workbench reports for the conversation, never from what you typed; if Workbench does not confirm it, the commander prints why and reads nothing.
- Replies are untrusted text, even from `mail` (a poisoned agent writes them), and are printed as plain text: control characters, escape sequences and invisible or direction-changing characters show as `^[`, `^M` and `<U+202E>`, a carriage return overwrites nothing, and nothing in a reply opens a password prompt. The region, buffer and file senders never reach a sandbox buffer: they ask the orchestrator.
- When drafts wait in the outbox, a sandbox reply ends with a button, "N drafts waiting: review", that opens the send-review screen in your own Emacs (`outbox-review`, from `~/.emacs.d`). The count is read from the outbox (`outbox-review-count`), never from the agent's words; without those functions there is no button.
- Nothing leaves the buffer: no transcript buffer, no `/save`, no input history file, and no reply text in the echo area, the unseen count's tooltip or a desktop notification (they say `a reply from sandbox: mail`). `/new`, `/mode`, `/answer`, `/away`, `/back`, `/start`, `/status` and `/save` are refused there. `/model`, `/effort`, `/compact`, `/usage` and `C-c C-c` work as for any conversation (Workbench refuses a model outside the profile's rule).
- `/resume` in the commander's own buffer lists sandboxed conversations as `sandbox: PROFILE`, with no words from them, and opens one in its buffer; `/resume current` there goes back to the commander.

## Options

| Variable | Default | Description |
|----------|---------|-------------|
| `emacs-os-commander-url` | `"http://localhost:8090"` | Workbench's chat API; with `https://` every request and both event streams use TLS |
| `emacs-os-commander-token-login` | `"emacs-os-commander"` | Login of the agent token's auth-source entry |
| `emacs-os-commander-user-token-login` | `"emacs-os-commander-as-user"` | Login of the optional delegate token's entry (see *Optional delegate token*) |
| `emacs-os-commander-directory` | this package's directory | Where the orchestrator runs; the token is scoped to it |
| `emacs-os-commander-new-driver` | `nil` | Driver of the conversations `/new` starts (`"claude"`, `"opencode"`), or `nil` for Workbench's pick |
| `emacs-os-commander-orchestrator-command` | `("claude" "--model" "sonnet" "--effort" "medium" "/workbench")` | What `/start` runs |
| `emacs-os-commander-tmux-session` | `"emacs-os-commander"` | The orchestrator's tmux session |
| `emacs-os-commander-buffer-name` | `"*emacs-os commander*"` | The buffer's name |
| `emacs-os-commander-prompt` | `"λ "` | The prompt |
| `emacs-os-commander-transcript-directory` | `"~/"` | Where `/save` puts transcripts |
| `emacs-os-commander-drop-down-height` | `0.4` | Height of the drop-down: a fraction of the frame, or lines |
| `emacs-os-commander-drop-down-duration` | `0.15` | Seconds the drop-down takes to slide; `0` for no animation |
| `emacs-os-commander-history-file` | `~/.emacs.d/emacs-os-commander-history` | Input history, or `nil` for none |
| `emacs-os-commander-wait-timeout` | `300` | Seconds one long poll for replies may last |
| `emacs-os-commander-retry-delay` | `5` | Seconds between tries when nobody listens |
| `emacs-os-commander-notify` | `mode-line` | How to tell of replies while the commander is hidden: `mode-line`, `desktop`, `both` or `nil` |
| `emacs-os-commander-inline-limit` | `4000` | Most characters of a request with its text inline; more goes as an attached file (at most 8000 count) |
| `emacs-os-commander-fence-languages` | elisp, cpp, javascript | A fenced block's language by major mode; other modes are named after themselves |
| `emacs-os-commander-usage-warning-percent` | `80` | Context use, in percent, the header line shows as a warning |

## How it works

Each line is a `POST` to Workbench's chat API with the agent token (or, to a conversation picked with `/new` or `/resume`, the delegate token). Workbench hands it to the session working in the token's project as a prompt (`[agent emacs-os-commander] ...`); that session does the work and answers with `wb chat reply`, and the commander prints the reply. Replies arrive through long polls, and the header line through one long-lived event stream, so nothing polls on a timer. The orchestrator's instructions live in this repository's `CLAUDE.md`: edit it to change how it answers.

## License

GPL-3.0-or-later.
