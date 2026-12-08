;;; emacs-os-commander.el --- Talk to the Workbench orchestrator from comint  -*- lexical-binding: t; -*-
;; Copyright (C) 2026 Adam Schaefers

;; Author: Adam Schaefers
;; Keywords: tools, comm, processes
;; URL: https://github.com/emacs-os/emacs-os-commander
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:
;;
;; The emacs-os commander: a comint buffer, like `M-x shell', where
;; the other end is an AI.  It is built for Workbench
;; (https://github.com/a-schaefers/workbench), the plugin harness that
;; turns Claude Code or OpenCode into an orchestrated studio, and does
;; nothing without it.  Each line you type goes to Workbench's chat API
;; (started by `wb server on', default http://localhost:8090) with an
;; agent token scoped to one project: this package's own directory,
;; whose CLAUDE.md tells the orchestrator how to answer.  The session
;; working there, in workbench mode, gets each line as a prompt, does
;; the work (usually by driving this Emacs over emacs-os-mcp) and
;; answers with `wb chat reply'.  The answer is printed here, like a
;; command's output.
;;
;; The token comes from auth-source, e.g. a line in ~/.authinfo:
;;
;;   machine localhost port 8090 login emacs-os-commander password wba-...
;;
;; An optional second token, a delegate's (wbu-, login
;; emacs-os-commander-as-user), speaks as you, for what Workbench keeps
;; from agent tokens: answering the orchestrator's questions and
;; permission prompts (/answer), starting and switching conversations
;; (/new, /resume), a permission mode that bypasses asking (/mode) and
;; marking you away (/away, /back).  Only you can make one, in your own
;; terminal.
;;
;; The header line follows the chat's event stream, so it shows the
;; orchestrator coming and going as it happens and, while a reply is
;; pending, what it is doing; it ends with the tmux command that
;; attaches to the orchestrator's session.  While the buffer is hidden,
;; the mode line counts the replies you have not seen.
;;
;; Lines starting with "/" are the commander's own: /help lists them.
;; `emacs-os-commander-start-orchestrator' (or /start) launches the
;; orchestrator session in tmux when none is running.  From any buffer,
;; `emacs-os-commander-send-region', `-send-buffer' and `-send-file'
;; ask about what you are looking at.
;;
;; Loading this file changes nothing; `emacs-os-commander' opens the buffer,
;; and `emacs-os-commander-buffer' suits `initial-buffer-choice'.

;;; Code:

(require 'auth-source)
(require 'cl-lib)
(require 'comint)
(require 'parse-time)
(require 'subr-x)
(require 'url)
(require 'url-http)

(defvar url-http-end-of-headers)
(defvar url-http-response-status)

;;;; Options

(defgroup emacs-os-commander nil
  "Talk to the Workbench orchestrator from a comint buffer."
  :group 'tools
  :prefix "emacs-os-commander-")

(defcustom emacs-os-commander-url "http://localhost:8090"
  "Base URL of Workbench's chat API, without a trailing slash."
  :type 'string)

(defcustom emacs-os-commander-token-login "emacs-os-commander"
  "Login of the agent token's auth-source entry.
The entry's host and port are taken from `emacs-os-commander-url'."
  :type 'string)

(defcustom emacs-os-commander-user-token-login "emacs-os-commander-as-user"
  "Login of the optional delegate token's auth-source entry.
A delegate token (wbu-, made with `wb server token add NAME --as-user')
speaks as you.  The commander uses it only for what Workbench keeps
from agent tokens: answering the orchestrator's questions, starting
and switching conversations, marking you away and a permission mode
that bypasses asking.
Without the entry those commands say how to make one.  The entry's host
and port are taken from `emacs-os-commander-url'."
  :type 'string)

(defun emacs-os-commander--source-directory ()
  "Return the directory of this package's source, symlinks resolved.
It holds the CLAUDE.md that tells the orchestrator how to answer."
  (file-name-directory
   (file-truename
    (expand-file-name "emacs-os-commander.el"
                      (file-name-directory
                       (or load-file-name buffer-file-name
                           (locate-library "emacs-os-commander")))))))

(defcustom emacs-os-commander-directory (emacs-os-commander--source-directory)
  "Project the orchestrator runs in and the agent token is scoped to.
The default is this package's own directory, whose CLAUDE.md tells the
orchestrator how to answer the commander."
  :type 'directory)

(defcustom emacs-os-commander-buffer-name "*emacs-os commander*"
  "Name of the commander buffer."
  :type 'string)

(defcustom emacs-os-commander-prompt "λ "
  "Prompt shown before each line of input."
  :type 'string)

(defcustom emacs-os-commander-wait-timeout 300
  "Seconds one long poll for replies may last (at most 600)."
  :type 'integer)

(defcustom emacs-os-commander-retry-delay 5
  "Seconds to wait before asking again when nobody listens."
  :type 'number)

(defcustom emacs-os-commander-tmux-session "emacs-os-commander"
  "Name of the tmux session the orchestrator runs in."
  :type 'string)

(defcustom emacs-os-commander-orchestrator-command
  '("claude" "--model" "sonnet" "--effort" "medium" "/workbench")
  "Command that starts the orchestrator in `emacs-os-commander-directory'."
  :type '(repeat string))

(defcustom emacs-os-commander-history-file
  (locate-user-emacs-file "emacs-os-commander-history")
  "File the input history is kept in, or nil to keep none."
  :type '(choice file (const nil)))

(defcustom emacs-os-commander-usage-warning-percent 80
  "Context use, in percent, from which the header line shows it as a warning."
  :type 'integer)

(defcustom emacs-os-commander-transcript-directory "~/"
  "Directory transcripts are saved in when no directory is given.
`/save' and `emacs-os-commander-save-transcript' name the file
emacs-os-commander-YYYY-MM-DD-HHMM.org there."
  :type 'directory)

(defcustom emacs-os-commander-drop-down-height 0.4
  "Height of the commander when `emacs-os-commander-drop-down' shows it.
A float is a fraction of the frame's height, an integer a number of lines."
  :type '(choice (float :tag "Fraction of the frame")
                 (integer :tag "Lines")))

(defcustom emacs-os-commander-drop-down-duration 0.15
  "Seconds the drop-down takes to slide down or up; 0 means at once."
  :type 'number)

;;;; Faces

(defface emacs-os-commander-accent
  '((t :inherit font-lock-keyword-face :weight bold))
  "Face of the commander's accents: the logo, the reply mark.")

(defface emacs-os-commander-title
  '((t :inherit font-lock-function-name-face :weight bold :height 1.2))
  "Face of the commander's title.")

(defface emacs-os-commander-dim
  '((t :inherit shadow))
  "Face of secondary text: hints, timings, labels.")

(defface emacs-os-commander-prompt
  '((t :inherit font-lock-builtin-face :weight bold))
  "Face of the commander's prompt.")

(defface emacs-os-commander-reply
  '((t :inherit default))
  "Face of the orchestrator's replies.")

(defface emacs-os-commander-code
  '((t :inherit font-lock-constant-face))
  "Face of `code' in replies.")

(defface emacs-os-commander-error
  '((t :inherit error))
  "Face of errors and refusals.")

(defface emacs-os-commander-sandbox
  '((t :inherit warning :weight bold))
  "Face of the header's note that a conversation is sandboxed.")

(defface emacs-os-commander-ok
  '((t :inherit success))
  "Face of the listening indicator.")

;;;; State

(defvar-local emacs-os-commander--sandbox nil
  "Profile name of the sandboxed conversation this buffer holds, or nil.
Non-nil only in a sandbox buffer (`emacs-os-commander--sandbox-buffer'),
never in the commander's own buffer: text of a sandboxed agent is
untrusted and must stay in buffers made for it.")

(defun emacs-os-commander--quiet-copy (orig &rest args)
  "Call ORIG with ARGS, `indicate-copied-region', but quietly in a sandbox.
A copy whose mark is out of sight echoes a sample of the copied text;
in a sandbox buffer that sample is the agent's words, and the echo
area is read by whoever reads Emacs.  There it says only \"Copied\"."
  (if (and emacs-os-commander--sandbox
           (not (pos-visible-in-window-p (mark t) (selected-window))))
      (message "Copied")
    (apply orig args)))

(advice-add 'indicate-copied-region :around #'emacs-os-commander--quiet-copy)

(defun emacs-os-commander-unload-function ()
  "Remove the advice the package puts on `indicate-copied-region'."
  (advice-remove 'indicate-copied-region #'emacs-os-commander--quiet-copy)
  nil)

(defvar emacs-os-commander--unseen-buffer nil
  "The sandbox buffer whose reply last counted as unseen, or nil.")

(defvar-local emacs-os-commander--pending 0
  "Number of requests sent and not yet answered in this buffer.")

(defvar-local emacs-os-commander--listener nil
  "The chat's listener as last reported: an alist, or nil for none.")

(defvar-local emacs-os-commander--health nil
  "Last health check: `listening', `idle', `down' or nil for unknown.")

(defvar-local emacs-os-commander--spinner-timer nil
  "Timer that animates the header line while a request is pending.")

(defvar-local emacs-os-commander--spinner-index 0
  "Current frame of the header line spinner.")

(defvar-local emacs-os-commander--stream nil
  "Network process of the chat's event stream, or nil.")

(defvar-local emacs-os-commander--stream-delay 1
  "Seconds before the event stream connects again after it drops.")

(defvar-local emacs-os-commander--away-flag nil
  "Non-nil means Workbench last said you are away from the computer.
Set from the answers to /away and /back; the header line shows it.")

(defvar-local emacs-os-commander--generation 0
  "Counter bumped by `emacs-os-commander-cancel' to drop pending waits.")

(defvar-local emacs-os-commander--thread nil
  "Id of the conversation lines go to, or nil for this directory's own.
An id is Workbench's (\"claude:...\" or \"opencode:...\").  /new sets
it to the conversation it starts; /resume sets and clears it, through
`emacs-os-commander--set-thread'.  While it is set, every request about
the conversation names it instead of the directory, with the delegate
token: the agent token may name only a conversation its own request
opened.  See `emacs-os-commander--target'.")

(defvar-local emacs-os-commander--thread-title nil
  "The picked conversation's title for the header: (ID . TITLE), or nil.
It holds the id too, so a title never outlives its conversation when
something else sets `emacs-os-commander--thread'.")

(defvar-local emacs-os-commander--thread-driver nil
  "The picked conversation's driver as last reported: (ID . DRIVER), or nil.
The header's green light labels the listener; a picked conversation
need not be the listener, so its driver is kept apart.")

(defvar-local emacs-os-commander--pending-target nil
  "Where the newest pending request went: (TARGET AS-USER), or nil.
TARGET is the alist the request named its conversation by, as
`emacs-os-commander--target' returns it, or nil while /new's
conversation is still opening; AS-USER is non-nil when it went with
the delegate token.  \\[emacs-os-commander-interrupt] interrupts that
conversation, whatever is picked since.  Each request gets a fresh
list, so an answer can tell whether its request is still the one
pending.")

(defvar-local emacs-os-commander--home-thread nil
  "Id of this directory's own conversation as Workbench last named it.
Learned from the answers to requests that name the directory, so a
usage event of another conversation in it is not taken for its own.")

(defvar-local emacs-os-commander--mode nil
  "The orchestrator's permission mode as last reported, or nil if unknown.")

(defvar-local emacs-os-commander--usage nil
  "The orchestrator's usage as last reported: an alist, or nil for none.
It has the chat's `thread', `context' and `limits'.")

(defconst emacs-os-commander--spinner-frames
  '("⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏")
  "Frames of the header line spinner.")

;;;; HTTP

(defun emacs-os-commander--find-token (login)
  "Return the auth-source secret for LOGIN at the chat's address, or nil."
  (let* ((url (url-generic-parse-url emacs-os-commander-url))
         (secret (plist-get (car (auth-source-search
                                  :host (url-host url)
                                  :port (number-to-string (url-port url))
                                  :user login
                                  :max 1))
                            :secret)))
    (if (functionp secret) (funcall secret) secret)))

(defun emacs-os-commander--token (&optional as-user)
  "Return the agent token from auth-source, or signal an error.
With AS-USER, return the delegate token instead; without its entry,
signal a `user-error' that says how to make one."
  (let ((url (url-generic-parse-url emacs-os-commander-url))
        (login (if as-user
                   emacs-os-commander-user-token-login
                 emacs-os-commander-token-login)))
    (or (emacs-os-commander--find-token login)
        ;; auth-source keeps a file's entries for a while: a line just
        ;; added to ~/.authinfo is found only once that copy is dropped.
        (progn (auth-source-forget-all-cached)
               (emacs-os-commander--find-token login))
        (if as-user
            (user-error "This needs a delegate token: wb server token add %s --as-user, then a line \"machine %s port %s login %s password TOKEN\" in ~/.authinfo"
                        login (url-host url) (url-port url) login)
          (error "No auth-source entry for %s at %s:%s"
                 login (url-host url) (url-port url))))))

(defun emacs-os-commander--user-token-p ()
  "Return t if a delegate token is set up for this chat."
  (and (emacs-os-commander--find-token emacs-os-commander-user-token-login)
       t))

(defun emacs-os-commander--parse-response ()
  "Return (STATUS . JSON) for the HTTP response in the current buffer.
JSON is an alist, or nil when the body is not JSON."
  (let ((status url-http-response-status)
        (json nil))
    (when (and (boundp 'url-http-end-of-headers) url-http-end-of-headers)
      (goto-char url-http-end-of-headers)
      (setq json (ignore-errors
                   (json-parse-buffer :object-type 'alist :array-type 'list
                                      :null-object nil :false-object nil))))
    (cons status json)))

(defun emacs-os-commander--headers (body &optional as-user)
  "Return the headers of a request; BODY non-nil means it sends JSON.
AS-USER non-nil sends the delegate token instead of the agent token."
  ;; Unibyte, or url.el refuses a request whose body has non-ASCII
  ;; bytes: auth-source returns the token as a multibyte string.
  `(("Authorization" . ,(encode-coding-string
                         (concat "Bearer " (emacs-os-commander--token as-user))
                         'utf-8))
    ,@(when body '(("Content-Type" . "application/json")))))

(defun emacs-os-commander--request-now (path &optional as-user)
  "GET PATH and return (STATUS . JSON) at once.
STATUS is nil when the chat did not answer within a few seconds.  For
what a prompt needs before it opens; the chat runs on this machine.
AS-USER non-nil sends the delegate token."
  (let* ((url-request-method "GET")
         (url-request-extra-headers (emacs-os-commander--headers nil as-user))
         (url-http-attempt-keepalives nil)
         (buffer (ignore-errors
                   (url-retrieve-synchronously
                    (concat emacs-os-commander-url path) t t 5))))
    (if (not buffer)
        (cons nil nil)
      (with-current-buffer buffer
        (prog1 (emacs-os-commander--parse-response)
          (kill-buffer buffer))))))

(defun emacs-os-commander--old-workbench-p (status json &optional as-user)
  "Return t if STATUS and JSON say this Workbench lacks the route.
A Workbench without it answers 404 not_found, or, to an agent token,
403 agent_forbidden: the route is outside that version's allow-list.
AS-USER non-nil means the request went with the delegate token, which
an older Workbench answers 404: its 403 agent_forbidden says the
delegate entry holds an agent token instead."
  (let ((code (alist-get 'code json)))
    (or (and (eql status 404) (member code '(nil "not_found")) t)
        (and (not as-user) (eql status 403) (equal code "agent_forbidden")))))

(defun emacs-os-commander--request (method path body callback &optional as-user)
  "Send METHOD to PATH with JSON BODY and call CALLBACK when answered.
PATH is relative to `emacs-os-commander-url'.  BODY is an alist or nil.
CALLBACK gets STATUS (an integer, or nil when the connection failed)
and the response's JSON.  AS-USER non-nil sends the delegate token,
for what Workbench keeps from agent tokens."
  (let ((url-request-method method)
        (url-request-extra-headers (emacs-os-commander--headers body as-user))
        (url-request-data
         (when body (encode-coding-string (json-serialize body) 'utf-8)))
        (url-http-attempt-keepalives nil)
        (called nil))
    ;; url.el may report a refused connection twice, or signal it at
    ;; once: CALLBACK runs exactly once either way.
    (condition-case nil
        (url-retrieve
         (concat emacs-os-commander-url path)
         (lambda (_status)
           ;; An HTTP error still leaves its status and body here; a
           ;; failed connection leaves neither, so STATUS is nil.
           (let ((result (emacs-os-commander--parse-response)))
             (kill-buffer (current-buffer))
             (unless called
               (setq called t)
               (funcall callback (car result) (cdr result)))))
         nil t t)
      (error (unless called
               (setq called t)
               (funcall callback nil nil))))))

(defun emacs-os-commander--token-refused-text (code as-user)
  "Return the line for a token Workbench refused with CODE.
AS-USER non-nil means the delegate token, else the agent token.  Only
a revoked token frees its name for `wb server token add'; Workbench
refuses to add a name that has a token already, so a token it does
not know (bad_token) is either a stale ~/.authinfo or needs a revoke
first."
  (let* ((login (if as-user
                    emacs-os-commander-user-token-login
                  emacs-os-commander-token-login))
         (add (if as-user
                  (format "wb server token add %s --as-user" login)
                (format "wb server token add %s --repo %s" login
                        (abbreviate-file-name
                         (directory-file-name
                          (expand-file-name emacs-os-commander-directory)))))))
    (format "The %s was refused (%s): %s"
            (if as-user "delegate token" "token") code
            (if (equal code "token_revoked")
                (format "%s, then update ~/.authinfo" add)
              (format "check that ~/.authinfo holds the token printed for %s; or wb server token revoke %s, then %s, and update ~/.authinfo"
                      login login add)))))

(defun emacs-os-commander--error-text (status json &optional as-user target)
  "Return a line describing the failed request with STATUS and JSON.
AS-USER non-nil means the request went with the delegate token, so a
refused token is that one.  TARGET is the alist the request named its
orchestrator by (see `emacs-os-commander--target'), or nil for the one
named now.  When it names a conversation, a missing conversation is
that one.  Call it in the commander buffer: the conversation picked
and its title are that buffer's."
  (let* ((code (alist-get 'code json))
         (text (alist-get 'error json))
         (target (or target (emacs-os-commander--target)))
         (thread (alist-get 'thread target)))
    (cond
     ((null status)
      (format "Workbench's chat isn't answering at %s (wb server on starts it)"
              emacs-os-commander-url))
     ;; A request that named a conversation: it is gone, and /start
     ;; would not bring it back.
     ((and thread
           (or (equal code "no_thread")
               (and (eql status 404)
                    (string-prefix-p "no conversation" (or text "")))))
      (format "Conversation %s is gone: /resume picks another, /resume current goes back"
              (emacs-os-commander--thread-label thread)))
     ((equal code "no_thread")
      (format "No orchestrator session in %s: /start launches one"
              (abbreviate-file-name
               (or (alist-get 'repo target) emacs-os-commander-directory))))
     ((member code '("bad_token" "token_revoked"))
      (emacs-os-commander--token-refused-text code as-user))
     ((and as-user (equal code "agent_forbidden"))
      (format "Workbench refused: the entry for %s holds an agent token; this needs a delegate token (wb server token add %s --as-user)"
              emacs-os-commander-user-token-login
              emacs-os-commander-user-token-login))
     (text (format "%s (%s)" text status))
     (t (format "HTTP %s" status)))))

;;;; Output

(defun emacs-os-commander--process ()
  "Return the commander's process in the current buffer."
  (get-buffer-process (current-buffer)))

(defun emacs-os-commander--remove-idle-prompt ()
  "Delete the prompt that ends the output, when idle and it is up.
Output that comes while the prompt is up (an answer to a command, a
prompt noted from the stream) goes before a fresh one instead of after
it.  Input typed after the prompt stays."
  (let* ((proc (emacs-os-commander--process))
         (mark (and proc (marker-position (process-mark proc))))
         (start (and mark (- mark (length emacs-os-commander-prompt)))))
    (when (and mark (= emacs-os-commander--pending 0) (>= start (point-min))
               (equal (buffer-substring-no-properties start mark)
                      emacs-os-commander-prompt)
               (emacs-os-commander--face-p
                'emacs-os-commander-prompt
                (get-text-property start 'font-lock-face)))
      (let ((inhibit-read-only t))
        (delete-region start mark)))))

(defconst emacs-os-commander--hidden-chars-regexp
  "[\000-\010\013-\037\177\u0080-\u009f\u200b-\u200f\u2028-\u202e\u2060-\u2069\ufeff]"
  "Characters a sandbox buffer shows visibly instead of acting on them.
Controls (but not newline and tab), the C1 range, zero-width and
bidirectional marks, line and paragraph separators.")

(defun emacs-os-commander--visible-chars (string)
  "Return STRING with its hidden characters shown as text.
Those are the ones `emacs-os-commander--hidden-chars-regexp' matches: a
control character shows as ^X, the others as <U+XXXX>."
  (replace-regexp-in-string
   emacs-os-commander--hidden-chars-regexp
   (lambda (match)
     (let ((char (aref match 0)))
       (cond ((< char 32) (string ?^ (+ char 64)))
             ((= char 127) "^?")
             (t (format "<U+%04X>" char)))))
   string t t))

(defun emacs-os-commander--emit (string)
  "Insert STRING as output, followed by a fresh prompt when idle.
A prompt already up moves below STRING.  In a sandbox buffer, control
characters and invisible marks in STRING show as text."
  (let ((proc (emacs-os-commander--process)))
    (when proc
      (emacs-os-commander--remove-idle-prompt)
      (comint-output-filter
       proc
       (concat (if emacs-os-commander--sandbox
                   (emacs-os-commander--visible-chars string)
                 string)
               (if (> emacs-os-commander--pending 0)
                   ""
                 (propertize emacs-os-commander-prompt
                             'font-lock-face 'emacs-os-commander-prompt)))))))

(defun emacs-os-commander--note (text &optional face)
  "Print TEXT as a one-line note in FACE (default `emacs-os-commander-dim')."
  (emacs-os-commander--emit
   (concat (propertize text 'font-lock-face (or face 'emacs-os-commander-dim))
           "\n"))
  (when (eq face 'emacs-os-commander-error)
    ;; A retried error prints again; it counts once.
    (emacs-os-commander--notify-unseen text t t)))

(defun emacs-os-commander--fontify-inline (line)
  "Return LINE with `code' and **bold** spans propertized."
  (let ((start 0) (out ""))
    (while (string-match "`\\([^`\n]+\\)`\\|\\*\\*\\([^*\n]+\\)\\*\\*" line start)
      (setq out (concat out
                        (substring line start (match-beginning 0))
                        (if (match-beginning 1)
                            (propertize (match-string 1 line)
                                        'font-lock-face 'emacs-os-commander-code)
                          (propertize (match-string 2 line)
                                      'font-lock-face 'bold)))
            start (match-end 0)))
    (concat out (substring line start))))

(defun emacs-os-commander--render (text)
  "Return reply TEXT laid out for the buffer: marked, indented, styled.
In a sandbox buffer it is marked and indented but not styled: the
agent's words are plain text, never shown in the commander's faces."
  (let ((lines (split-string (string-trim-right text) "\n"))
        (first t)
        (out nil))
    (dolist (line lines)
      (let ((body (cond
                   (emacs-os-commander--sandbox line)
                   ((string-match "\\`\\([ \t]*\\)[-*] \\(.*\\)" line)
                    (concat (match-string 1 line) "• "
                            (emacs-os-commander--fontify-inline
                             (match-string 2 line))))
                   ((string-match "\\`#+ +\\(.*\\)" line)
                    (propertize (match-string 1 line) 'font-lock-face 'bold))
                   (t (emacs-os-commander--fontify-inline line)))))
        (push (concat (if first
                          (propertize "◆ " 'font-lock-face 'emacs-os-commander-accent)
                        "  ")
                      body)
              out)
        (setq first nil)))
    (concat (string-join (nreverse out) "\n") "\n")))

(defun emacs-os-commander--driver-label (driver)
  "Return a short label for DRIVER, an alist from the chat API."
  (let ((parts (delq nil (mapcar (lambda (key) (alist-get key driver))
                                 '(tool model effort)))))
    (if parts
        (mapconcat (lambda (part) (format "%s" part)) parts " · ")
      "orchestrator")))

(declare-function outbox-review "outbox-review" ())
(declare-function outbox-review-count "outbox-review" ())

(defun emacs-os-commander--drafts-line ()
  "Return a line with a button for the drafts waiting for review, or \"\".
Only in a sandbox buffer, and only when ~/.emacs.d's review screen
is loaded.  The count comes from the outbox itself, through
`outbox-review-count', never from the agent's words."
  (let ((count (and emacs-os-commander--sandbox
                    (fboundp 'outbox-review-count)
                    (ignore-errors (outbox-review-count)))))
    (if (and (integerp count) (> count 0))
        (concat "  "
                (buttonize (format "%d draft%s waiting: review"
                                   count (if (= count 1) "" "s"))
                           (lambda (_) (outbox-review))
                           nil "Open the review screen in your own Emacs")
                "\n")
      "")))

(defun emacs-os-commander--print-reply (reply started)
  "Print REPLY, a row from the chat API, for a request sent at STARTED."
  (let ((text (or (alist-get 'text reply) "")))
    (emacs-os-commander--emit
     (concat (emacs-os-commander--render text)
             (propertize (format "  %s · %.0fs\n"
                                 (emacs-os-commander--driver-label
                                  (alist-get 'driver reply))
                                 (float-time (time-since started)))
                         'font-lock-face 'emacs-os-commander-dim)
             (emacs-os-commander--drafts-line)
             "\n"))
    (emacs-os-commander--notify-unseen text)))

;;;; Header line

(defun emacs-os-commander--attach-command ()
  "Return the shell command that attaches to the orchestrator's session."
  (format "tmux attach -t %s" emacs-os-commander-tmux-session))

(defconst emacs-os-commander--activity-min-width 12
  "Fewest columns worth showing the activity in; with less, \"thinking\".")

(defun emacs-os-commander--pending-label (room)
  "Return the spinner and what the orchestrator is doing, in ROOM columns.
Empty while no reply is pending.  The activity replaces \"thinking\"
when there is one and it fits; see `emacs-os-commander--activity-text'."
  (if (= emacs-os-commander--pending 0)
      ""
    (let* ((head (format "   %s " (nth emacs-os-commander--spinner-index
                                       emacs-os-commander--spinner-frames)))
           (count (if (> emacs-os-commander--pending 1)
                      (format " (%d)" emacs-os-commander--pending)
                    ""))
           (activity (emacs-os-commander--activity-text
                      (- room (string-width head) (string-width count)))))
      (concat (propertize head 'face 'emacs-os-commander-accent)
              (or activity (propertize "thinking" 'face 'emacs-os-commander-accent))
              (propertize count 'face 'emacs-os-commander-accent)))))

(defconst emacs-os-commander--header-segments
  '(brand sandbox listener mode away thread usage asks attach)
  "The header line's segments, besides the spinner and the activity.")

(defconst emacs-os-commander--header-shrink-steps
  '((brand . short) (attach . none) (asks . short) (listener . short)
    (usage . none) (thread . short) (mode . short) (thread . none)
    (mode . none) (away . none))
  "How the header line makes room in a narrow window, step by step.
Each step is (SEGMENT . FORM): FORM `short' shortens SEGMENT, `none'
leaves it out.  Steps are taken in order until the header fits.")

(defun emacs-os-commander--brand-segment (short)
  "Return the header's name of the commander; SHORT means just its mark."
  (if short
      (propertize " ◆ " 'face 'emacs-os-commander-accent)
    (concat (propertize " ◆ emacs-os " 'face 'emacs-os-commander-accent)
            (propertize "commander  " 'face 'emacs-os-commander-dim))))

(defun emacs-os-commander--listener-segment (short)
  "Return the header's word on the orchestrator: listening, and its driver.
SHORT means the driver's tool alone, or a shorter word."
  (let ((driver (alist-get 'driver emacs-os-commander--listener)))
    (pcase emacs-os-commander--health
      ('listening
       (concat (propertize "● " 'face 'emacs-os-commander-ok)
               (if short
                   (format "%s" (or (alist-get 'tool driver) "orchestrator"))
                 (emacs-os-commander--driver-label driver))))
      ('idle (propertize (if short "○ idle" "○ nobody listening") 'face 'warning))
      ('down (propertize (if short "✕ down" "✕ chat down")
                         'face 'emacs-os-commander-error))
      (_ (propertize (if short "…" "… checking") 'face 'emacs-os-commander-dim)))))

(defun emacs-os-commander--thread-segment (short)
  "Return the header's note of the picked conversation, or \"\".
SHORT cuts its title short."
  (if (not emacs-os-commander--thread)
      ""
    (propertize (format "   → %s"
                        (if short
                            (truncate-string-to-width
                             (emacs-os-commander--thread-label) 14 nil nil "…")
                          (emacs-os-commander--thread-label)))
                'face 'emacs-os-commander-accent
                'help-echo (format "Lines go to %s%s as you; /resume current goes back"
                                   emacs-os-commander--thread
                                   (let ((driver emacs-os-commander--thread-driver))
                                     (if (equal (car driver) emacs-os-commander--thread)
                                         (format " (%s)" (emacs-os-commander--driver-label
                                                          (cdr driver)))
                                       ""))))))

(defun emacs-os-commander--attach-segment ()
  "Return the header's attach command, the way into the orchestrator."
  (propertize (emacs-os-commander--attach-command)
              'face 'emacs-os-commander-dim
              'help-echo "Attach to the orchestrator's tmux session"))

(defun emacs-os-commander--sandbox-segment ()
  "Return the header's note of a sandboxed conversation, or \"\".
It is never shortened or left out, whatever the window's width."
  (if emacs-os-commander--sandbox
      (propertize (format " sandbox: %s " emacs-os-commander--sandbox)
                  'face 'emacs-os-commander-sandbox
                  'help-echo "A sandboxed agent in a sandboxed Emacs, apart from your own")
    ""))

(defun emacs-os-commander--header-segment (name form)
  "Return the header segment NAME in FORM: `full', `short' or `none'.
A sandbox buffer has only the brand, the sandbox note, the usage and
the spinner: the orchestrator's listener, mode, asks and attach command
say nothing about it."
  (let ((short (eq form 'short)))
    (if (or (eq form 'none)
            (and emacs-os-commander--sandbox
                 (memq name '(listener mode away thread asks attach))))
        ""
      (pcase name
        ('sandbox (emacs-os-commander--sandbox-segment))
        ('brand (emacs-os-commander--brand-segment short))
        ('listener (emacs-os-commander--listener-segment short))
        ('mode (emacs-os-commander--mode-label short))
        ('away (emacs-os-commander--away-segment))
        ('thread (emacs-os-commander--thread-segment short))
        ('usage (emacs-os-commander--usage-header))
        ('asks (emacs-os-commander--asks-header short))
        ('attach (emacs-os-commander--attach-segment))))))

(defun emacs-os-commander--header-measure (forms)
  "Return the header's segments as (NAME . TEXT), each in its form in FORMS."
  (mapcar (lambda (form)
            (cons (car form)
                  (emacs-os-commander--header-segment (car form) (cdr form))))
          forms))

(defun emacs-os-commander--header-width (segments)
  "Return the columns SEGMENTS, a list of (NAME . TEXT), take together."
  (apply #'+ (mapcar (lambda (segment) (string-width (cdr segment))) segments)))

(defun emacs-os-commander--header ()
  "Return the header line of the commander.
From the left: the name, whether the orchestrator listens and its
driver, the permission mode, away, the picked conversation, the
context's share, the spinner with what the orchestrator is doing,
and the prompts waiting on you.  It ends, flush right, with the tmux
command that attaches to the orchestrator: a way in when the chat is
not enough.  In a narrow window the segments are shortened or left
out in the order of `emacs-os-commander--header-shrink-steps', and
what the orchestrator is doing gets the room left."
  (let* ((width (window-total-width)) ; The window being drawn.
         (forms (mapcar (lambda (name) (cons name 'full))
                        emacs-os-commander--header-segments))
         (steps emacs-os-commander--header-shrink-steps)
         ;; The spinner and "thinking", or the shortest activity worth
         ;; showing, stay; the space before the attach command too.
         (reserve (+ 1 (string-width (emacs-os-commander--pending-label 0))
                     (if (and (> emacs-os-commander--pending 0)
                              (emacs-os-commander--activity-line))
                         (max 0 (- emacs-os-commander--activity-min-width
                                   (string-width "thinking")))
                       0)))
         (segments (emacs-os-commander--header-measure forms)))
    (while (and steps
                (> (+ (emacs-os-commander--header-width segments) reserve)
                   width))
      (setf (alist-get (caar steps) forms) (cdar steps))
      (setq steps (cdr steps)
            segments (emacs-os-commander--header-measure forms)))
    (let ((attach (alist-get 'attach segments))
          (room (- width (emacs-os-commander--header-width segments) 1)))
      (concat
       (mapconcat (lambda (name) (alist-get name segments))
                  '(brand sandbox listener mode away thread usage) "")
       (emacs-os-commander--pending-label room)
       (alist-get 'asks segments)
       (if (string-empty-p attach)
           ""
         (concat (propertize " " 'display
                             `(space :align-to (- right ,(1+ (string-width attach)))))
                 attach))))))

(defun emacs-os-commander--spin (buffer)
  "Advance the spinner of BUFFER and redraw its header line."
  (if (not (buffer-live-p buffer))
      nil
    (with-current-buffer buffer
      (setq emacs-os-commander--spinner-index
            (% (1+ emacs-os-commander--spinner-index)
               (length emacs-os-commander--spinner-frames)))
      (force-mode-line-update))))

(defun emacs-os-commander--set-pending (delta)
  "Add DELTA to the pending count and start or stop the spinner."
  (setq emacs-os-commander--pending (max 0 (+ emacs-os-commander--pending delta)))
  (cond
   ((and (> emacs-os-commander--pending 0) (not emacs-os-commander--spinner-timer))
    (setq emacs-os-commander--spinner-timer
          (run-at-time 0 0.1 #'emacs-os-commander--spin (current-buffer))))
   ((and (= emacs-os-commander--pending 0) emacs-os-commander--spinner-timer)
    (cancel-timer emacs-os-commander--spinner-timer)
    (setq emacs-os-commander--spinner-timer nil)))
  ;; Answered, cancelled or interrupted: what it was doing is over.
  (when (= emacs-os-commander--pending 0)
    (setq emacs-os-commander--pending-target nil)
    (emacs-os-commander--activity-clear))
  (force-mode-line-update))

(defun emacs-os-commander--refresh-health (&optional callback)
  "Ask the chat whether a driver listens; then call CALLBACK, if any."
  (let ((buffer (current-buffer)))
    (emacs-os-commander--request
     "GET" "/api/v1/health" nil
     (lambda (status json)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq emacs-os-commander--health
                 (cond ((not (eql status 200)) 'down)
                       ((alist-get 'listening json) 'listening)
                       (t 'idle))
                 emacs-os-commander--listener
                 (when (alist-get 'listening json)
                   `((driver . ,(alist-get 'driver json)))))
           (force-mode-line-update)
           (when callback (funcall callback))))))))

;;;; The event stream

;; One long-lived GET of /api/v1/stream per commander.  The chat
;; pushes a `state' event on connect and a `patch' whenever the listener
;; changes, so the header follows the orchestrator coming and going
;; without asking.  url.el can't hand over a body as it arrives, so this
;; speaks HTTP/1.0 over a plain network process.

(defconst emacs-os-commander--stream-max-delay 30
  "Longest pause, in seconds, between attempts to reconnect the stream.")

(defun emacs-os-commander--set-listener (listener)
  "Record LISTENER, the chat's listener or nil, and redraw the header."
  (setq emacs-os-commander--listener listener
        emacs-os-commander--health (if listener 'listening 'idle))
  (force-mode-line-update))

(defun emacs-os-commander--stream-event (buffer event)
  "Apply EVENT, a raw server-sent event, to BUFFER."
  (let (type data)
    (dolist (line (split-string event "\n"))
      (cond ((string-prefix-p "event:" line)
             (setq type (string-trim (substring line 6))))
            ((string-prefix-p "data:" line)
             (setq data (concat (and data (concat data "\n"))
                                (string-trim-left (substring line 5)))))))
    (when (and (member type '("state" "patch" "driver" "usage" "activity"))
               data)
      (let ((json (ignore-errors
                    (json-parse-string data :object-type 'alist
                                       :array-type 'list :null-object nil
                                       :false-object nil))))
        (with-current-buffer buffer
          (cond ((not (consp json)))
                ((equal type "usage")
                 (emacs-os-commander--set-usage json))
                ((equal type "activity")
                 (emacs-os-commander--activity-event json))
                ((equal type "driver")
                 (emacs-os-commander--set-driver-info
                  (or (alist-get 'driver json) json)
                  (alist-get 'thread json) t))
                ((assq 'listener json)
                 (emacs-os-commander--set-listener
                  (alist-get 'listener json))))
          ;; `state' comes first on every connection: a resync, so the
          ;; usage and activity events missed while it was down are
          ;; made up for.
          (when (equal type "state")
            (emacs-os-commander--usage-refresh)
            (emacs-os-commander--activity-refresh)))))))

(defun emacs-os-commander--listener-thread-p (thread)
  "Return t if THREAD, a conversation's id, is the listener's.
An id is the driver's name, a colon and the session's id; the
listener names its session."
  (let ((session (alist-get 'session emacs-os-commander--listener)))
    (and (stringp thread) (stringp session) (not (string-empty-p session))
         (or (equal thread session)
             (string-suffix-p (concat ":" session) thread))
         t)))

(defun emacs-os-commander--set-driver-info (driver &optional thread unasked)
  "Record DRIVER, the tool, model and effort of the conversation THREAD.
THREAD is the conversation's id, or nil when the answer names none.
UNASKED non-nil means DRIVER came on the stream, not as the answer to
a request about the conversation the commander names.  The header's
green light shows DRIVER only when it is the listener's: THREAD is the
listener's, or, when THREAD or the listener's session is unknown, no
conversation is picked.  A picked conversation's driver is kept
apart, for the header's note of it."
  (let ((known (and (stringp thread)
                    (stringp (alist-get 'session emacs-os-commander--listener)))))
    (when (and emacs-os-commander--thread
               (not unasked)
               (or (not (stringp thread))
                   (equal thread emacs-os-commander--thread)))
      (setq emacs-os-commander--thread-driver
            (cons emacs-os-commander--thread driver)))
    (when (and emacs-os-commander--listener
               (if known
                   (emacs-os-commander--listener-thread-p thread)
                 (not emacs-os-commander--thread)))
      (setf (alist-get 'driver emacs-os-commander--listener) driver))
    (force-mode-line-update)))

(defun emacs-os-commander--stream-filter (proc string)
  "Read STRING from the event stream PROC and apply each whole event."
  (let ((buffer (process-get proc 'emacs-os-commander-buffer))
        (data (concat (process-get proc 'emacs-os-commander-data)
                      (string-replace "\r" "" string))))
    (when (and (not (process-get proc 'emacs-os-commander-body))
               (string-match "\n\n" data))
      (let ((head (substring data 0 (match-beginning 0))))
        (setq data (substring data (match-end 0)))
        (process-put proc 'emacs-os-commander-body t)
        (unless (string-match-p "\\`HTTP/[0-9.]+ 200" head)
          (process-put proc 'emacs-os-commander-refused head)
          (delete-process proc))))
    (when (and (process-get proc 'emacs-os-commander-body)
               (buffer-live-p buffer))
      (while (string-match "\n\n" data)
        (let ((event (substring data 0 (match-beginning 0))))
          (setq data (substring data (match-end 0)))
          (funcall (or (process-get proc 'emacs-os-commander-on-event)
                       #'emacs-os-commander--stream-event)
                   buffer event)))
      (with-current-buffer buffer
        (setq emacs-os-commander--stream-delay 1)))
    (process-put proc 'emacs-os-commander-data data)))

(defun emacs-os-commander--stream-sentinel (proc event)
  "Send the request once PROC connects; reconnect when it ends.
EVENT is the process event string."
  (let ((buffer (process-get proc 'emacs-os-commander-buffer)))
    (cond
     ((string-prefix-p "open" event)
      (let ((url (url-generic-parse-url emacs-os-commander-url)))
        (process-send-string
         proc
         (format (concat "GET /api/v1/stream HTTP/1.0\r\nHost: %s:%d\r\n"
                         "Authorization: Bearer %s\r\n"
                         "Accept: text/event-stream\r\n\r\n")
                 (url-host url) (url-port url)
                 (process-get proc 'emacs-os-commander-token)))
        (process-put proc 'emacs-os-commander-token nil)))
     ((and (not (process-live-p proc)) (buffer-live-p buffer))
      (with-current-buffer buffer
        (when (eq emacs-os-commander--stream proc)
          (setq emacs-os-commander--stream nil)
          (when (or (process-get proc 'emacs-os-commander-refused)
                    (not (process-get proc 'emacs-os-commander-body)))
            (setq emacs-os-commander--health 'down)
            (force-mode-line-update))
          (run-at-time emacs-os-commander--stream-delay nil
                       #'emacs-os-commander--stream-open buffer)
          (setq emacs-os-commander--stream-delay
                (min emacs-os-commander--stream-max-delay
                     (* 2 emacs-os-commander--stream-delay)))))))))

(declare-function gnutls-available-p "gnutls.c" ())
(declare-function gnutls-boot-parameters "gnutls" (&rest params))

(defun emacs-os-commander--connect (name sentinel)
  "Open a connection to the chat for an event stream named NAME.
SENTINEL sends the request once the connection is open.  For an
https URL the connection is TLS, and opens only once the handshake
and the certificate check are done, so the token never crosses the
network in the clear; any scheme but http and https opens nothing.
Return the process, or nil."
  (let* ((url (url-generic-parse-url emacs-os-commander-url))
         (scheme (url-type url))
         (tls (equal scheme "https")))
    (when (and (member scheme '("http" "https"))
               (or (not tls)
                   (and (require 'gnutls nil t) (gnutls-available-p))))
      (ignore-errors
        (make-network-process
         :name name :host (url-host url) :service (url-port url)
         :nowait t :noquery t :coding 'utf-8
         :tls-parameters (and tls
                              (cons 'gnutls-x509pki
                                    (gnutls-boot-parameters
                                     :hostname (url-host url))))
         :filter #'emacs-os-commander--stream-filter
         :sentinel sentinel)))))

(defun emacs-os-commander--stream-open (buffer)
  "Connect BUFFER's event stream, unless it is connected or gone."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless (process-live-p emacs-os-commander--stream)
        (let* ((token (ignore-errors (emacs-os-commander--token)))
               (proc (and token
                          (emacs-os-commander--connect
                           "emacs-os-commander-stream"
                           #'emacs-os-commander--stream-sentinel))))
          (if (not proc)
              (progn
                (setq emacs-os-commander--health 'down)
                (force-mode-line-update))
            (process-put proc 'emacs-os-commander-buffer buffer)
            (process-put proc 'emacs-os-commander-token token)
            (setq emacs-os-commander--stream proc)))))))

(defun emacs-os-commander--stream-close ()
  "Close the current buffer's event stream for good."
  (let ((proc emacs-os-commander--stream))
    (setq emacs-os-commander--stream nil)
    (when (processp proc)
      (delete-process proc))))

;;;; Talking to the orchestrator

(defun emacs-os-commander--finish (buffer generation)
  "Mark one request of BUFFER done, unless GENERATION was cancelled."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (= generation emacs-os-commander--generation)
        (emacs-os-commander--set-pending -1)
        (emacs-os-commander--emit "")))))

(defun emacs-os-commander--wait (buffer generation after started
                                        &optional answered as-user)
  "Wait for replies in BUFFER to the chat row AFTER, sent at STARTED.
GENERATION drops the wait when `emacs-os-commander-cancel' ran since.
ANSWERED is non-nil once a reply was printed.  AS-USER non-nil waits
with the delegate token, for a row it sent: an agent token sees only
its own rows."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (= generation emacs-os-commander--generation)
        (condition-case err
            (let ((asked (current-time)))
              (emacs-os-commander--request
               "GET"
               (format "/api/v1/wait?profiles=1&after=%s&timeout=%d"
                       (url-hexify-string after) emacs-os-commander-wait-timeout)
               nil
               (lambda (status json)
                 (emacs-os-commander--on-wait buffer generation after started
                                              answered status json as-user asked))
               as-user))
          (error
           (emacs-os-commander--note (error-message-string err)
                                     'emacs-os-commander-error)
           (emacs-os-commander--finish buffer generation)))))))

(defun emacs-os-commander--retry (buffer generation after started answered
                                         &optional as-user)
  "Call `emacs-os-commander--wait' with these arguments after a pause.
BUFFER, GENERATION, AFTER, STARTED, ANSWERED and AS-USER are passed on."
  (run-at-time emacs-os-commander-retry-delay nil
               #'emacs-os-commander--wait buffer generation after started answered
               as-user))

(defun emacs-os-commander--wait-next (buffer generation after started answered
                                             json as-user asked)
  "Go on after a long poll answered with JSON, or finish the request.
BUFFER, GENERATION, AFTER, STARTED, ANSWERED and AS-USER are as for
`emacs-os-commander--wait'; AFTER is the newest row seen.  ASKED is
when the poll was sent.

The listener is the session that listens for the directory, so it
tells only of a request to the directory.  A conversation picked with
/new or /resume (AS-USER) may be one Workbench runs itself, with no
listener at all: only `done' ends its wait, and a poll that came back
at once, with nothing new, is asked again after a pause."
  (let ((listener (alist-get 'listener json)))
    (cond
     ((alist-get 'done json)
      (emacs-os-commander--finish buffer generation))
     (as-user
      (if (or (alist-get 'replies json)
              (and asked (>= (float-time (time-since asked))
                             emacs-os-commander-retry-delay)))
          (emacs-os-commander--wait buffer generation after started answered
                                    as-user)
        (emacs-os-commander--retry buffer generation after started answered
                                   as-user)))
     ((and (null listener) answered)
      ;; Nobody listens, and an answer came: take it as the answer.
      (emacs-os-commander--finish buffer generation))
     ((null listener)
      (emacs-os-commander--retry buffer generation after started answered
                                 as-user))
     (t
      (emacs-os-commander--wait buffer generation after started answered
                                as-user)))))

(defun emacs-os-commander--on-wait (buffer generation after started answered
                                           status json &optional as-user asked)
  "Handle a long poll's STATUS and JSON for the row AFTER in BUFFER.
GENERATION, STARTED, ANSWERED and AS-USER are as for
`emacs-os-commander--wait'; ASKED is when the poll was sent, or nil.
The answer's listener is recorded for the header only for a request
to the directory, not to a picked conversation (AS-USER)."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (= generation emacs-os-commander--generation)
        (let ((replies (alist-get 'replies json))
              (listener (alist-get 'listener json)))
          (cond
           ((eql status 410)
            (emacs-os-commander--note
             "Nobody read that in 6 hours, so it expired: send it again."
             'emacs-os-commander-error)
            (emacs-os-commander--finish buffer generation))
           ((not (eql status 200))
            (emacs-os-commander--note
             (emacs-os-commander--error-text
              status json as-user (car emacs-os-commander--pending-target))
             'emacs-os-commander-error)
            (if (memq status '(nil 502 503 504))
                (emacs-os-commander--retry buffer generation after started answered
                                           as-user)
              (emacs-os-commander--finish buffer generation)))
           (t
            (unless as-user
              (setq emacs-os-commander--listener listener
                    emacs-os-commander--health (if listener 'listening 'idle)))
            (emacs-os-commander--activity-note-answer json)
            (dolist (reply replies)
              (emacs-os-commander--print-reply reply started))
            (emacs-os-commander--waiting-on-user
             (alist-get 'waiting_on_user json) replies)
            (emacs-os-commander--wait-next
             buffer generation (or (alist-get 'id (car (last replies))) after)
             started (or answered replies) json as-user asked))))))))

(defun emacs-os-commander--as-user-p ()
  "Return t if requests speak as the user: a conversation is picked.
See `emacs-os-commander--thread'."
  (and emacs-os-commander--thread t))

(defun emacs-os-commander--target-as-user-p (target)
  "Return t if a request naming TARGET went with the delegate token.
TARGET is as `emacs-os-commander--target' returns; nil means the one
named now.  A request names a conversation as the user."
  (if target
      (and (assq 'thread target) t)
    (emacs-os-commander--as-user-p)))

;; The delegate token speaks as you: what goes with it is your own
;; message, your yes to a permission, your choice of mode.  The
;; orchestrator drives this same Emacs over emacs-os-mcp, whose
;; run_command answers ordinary prompts, so a plain prompt is no proof
;; that you are there.  Whatever speaks as you is refused while an
;; emacs-os-mcp tool call injects input (its `run_command', `send_keys',
;; `type_text' and `minibuffer'), and checked again after each prompt,
;; which that tool could have answered.  This guards the commands, not
;; the token: Lisp evaluated in this Emacs can read the token itself,
;; which is why the orchestrator's CLAUDE.md forbids it.

(defun emacs-os-commander--driven-p ()
  "Return t if an emacs-os-mcp tool call is driving Emacs right now.
Input read meanwhile came from the tool, not from you."
  (and (or (bound-and-true-p emacs-os-mcp--answers)
           (bound-and-true-p emacs-os-mcp--driving))
       t))

(defun emacs-os-commander--check-owner (what)
  "Signal a `user-error' when an emacs-os-mcp tool call drives Emacs.
WHAT says what was asked, as \"answer a prompt\": only you may do it,
at the keyboard."
  (when (emacs-os-commander--driven-p)
    (user-error "Only you may %s, at the keyboard: refused while emacs-os-mcp drives Emacs"
                what)))

(defun emacs-os-commander--target ()
  "Return the alist a request names its orchestrator by.
That is the conversation picked by /new or /resume (`thread'), else
this directory (`repo').  Requests that name it go with the delegate
token while it is a conversation: see `emacs-os-commander--as-user-p'."
  (if emacs-os-commander--thread
      `((thread . ,emacs-os-commander--thread))
    `((repo . ,(expand-file-name emacs-os-commander-directory)))))

(defun emacs-os-commander--target-query ()
  "Return the query string that names the orchestrator, as \"repo=...\"."
  (pcase-let ((`((,key . ,value)) (emacs-os-commander--target)))
    (format "%s=%s" key (url-hexify-string value))))

(defun emacs-os-commander--cid ()
  "Return a fresh client id for a message, so a retry never lands twice."
  (format "cc-%x-%08x" (floor (float-time)) (random 4294967296)))

(defun emacs-os-commander--send (text &optional files)
  "Send TEXT to the orchestrator and print its replies when they come.
FILES is a list of upload ids to attach to it.  With a conversation
picked (`emacs-os-commander--thread'), TEXT goes to it as the user's,
with the delegate token; else to this directory's conversation."
  (let ((buffer (current-buffer))
        (generation emacs-os-commander--generation)
        (started (current-time))
        (as-user (emacs-os-commander--as-user-p))
        (target (emacs-os-commander--target)))
    (emacs-os-commander--set-pending 1)
    (setq emacs-os-commander--pending-target (list target as-user))
    (condition-case err
        (progn
          (when as-user
            (emacs-os-commander--check-owner "speak as yourself"))
          (emacs-os-commander--request
           "POST" "/api/v1/send"
           `((text . ,text)
             ,@target
             (cid . ,(emacs-os-commander--cid))
             ,@(when files `((files . ,(vconcat files)))))
           (lambda (status json)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer
                 (if (not (eql status 200))
                     (progn
                       (emacs-os-commander--note
                        (emacs-os-commander--error-text status json as-user target)
                        'emacs-os-commander-error)
                       (emacs-os-commander--finish buffer generation))
                   (unless as-user
                     ;; A picked conversation's listener is not the
                     ;; directory's, and the header shows the directory's.
                     (emacs-os-commander--set-listener (alist-get 'listener json))
                     ;; Null: whichever listens, so no id to hold to.
                     (setq emacs-os-commander--home-thread
                           (and (stringp (alist-get 'thread json))
                                (alist-get 'thread json))))
                   (emacs-os-commander--activity-note-answer json)
                   ;; A turn already running sends no change until its
                   ;; next step: read where it is now.
                   (emacs-os-commander--activity-refresh)
                   (emacs-os-commander--wait buffer generation
                                             (alist-get 'id (alist-get 'message json))
                                             started nil as-user)))))
           as-user))
      (error
       (emacs-os-commander--note (error-message-string err) 'emacs-os-commander-error)
       (emacs-os-commander--finish buffer generation)))))

;;;; Model and effort

(defun emacs-os-commander--driver-path ()
  "Return the chat path of the orchestrator's driver.
It names the conversation picked by /resume, else this directory."
  (concat "/api/v1/driver?" (emacs-os-commander--target-query)))

(defun emacs-os-commander--driver-error (status json &optional target)
  "Return a line describing a failed driver request with STATUS and JSON.
TARGET is the alist the request named, or nil for the one named now."
  (let ((as-user (emacs-os-commander--target-as-user-p target)))
    (if (emacs-os-commander--old-workbench-p status json as-user)
        "This Workbench cannot set the model or effort yet"
      (emacs-os-commander--error-text status json as-user target))))

(defun emacs-os-commander--driver-choices ()
  "Return the chat's answer about the driver: current values and choices.
Signal a `user-error' when the chat cannot give it."
  (pcase-let ((`(,status . ,json)
               (emacs-os-commander--request-now
                (emacs-os-commander--driver-path)
                (emacs-os-commander--as-user-p))))
    (unless (eql status 200)
      (user-error "%s" (emacs-os-commander--driver-error status json)))
    json))

(defun emacs-os-commander--read-model (choices)
  "Read a model with completion from CHOICES, the chat's driver answer.
Any name is accepted; the list holds the current model, those set
before in this directory and the owner's own list."
  (let* ((current (alist-get 'model (alist-get 'driver choices)))
         (models (alist-get 'models choices))
         (completion-extra-properties
          (list :annotation-function
                (lambda (id)
                  (let ((model (seq-find (lambda (m) (equal (alist-get 'id m) id))
                                         models)))
                    (format "  %s%s" (or (alist-get 'label model) "")
                            (propertize (format "  %s" (or (alist-get 'source model) ""))
                                        'face 'completions-annotations)))))))
    (completing-read (format-prompt "Model" current)
                     (delete-dups (mapcar (lambda (m) (alist-get 'id m)) models))
                     nil nil nil nil current)))

(defun emacs-os-commander--read-effort (choices)
  "Read an effort level with completion from CHOICES, the driver answer."
  (let ((driver (alist-get 'driver choices))
        (efforts (alist-get 'efforts choices)))
    (unless efforts
      (user-error "Model %s has no effort levels" (alist-get 'model driver)))
    (completing-read (format-prompt "Effort" (alist-get 'effort driver))
                     efforts nil t nil nil (alist-get 'effort driver))))

(defun emacs-os-commander--driver-set (buffer status json report
                                              &optional target)
  "Show in BUFFER the answer STATUS and JSON to a driver change.
REPORT is called with the line to show and non-nil when it failed.
TARGET is the alist the change named, or nil for the one named now."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (eql status 200))
          (funcall report (emacs-os-commander--driver-error status json target) t)
        (let ((driver (alist-get 'driver json)))
          (emacs-os-commander--set-driver-info driver (alist-get 'thread json))
          ;; Either may be null: nothing set and nothing reported yet.
          (funcall report
                   (format "Model: %s · effort: %s, from the next turn"
                           (or (alist-get 'model driver) "default")
                           (or (alist-get 'effort driver) "default"))
                   nil))))))

(defun emacs-os-commander--set-driver (fields report)
  "Ask the chat to set the orchestrator's FIELDS, then call REPORT.
FIELDS is an alist with `model', `effort' or both.  REPORT is called
in the commander buffer with a line and non-nil when it failed."
  (let ((buffer (current-buffer))
        (target (emacs-os-commander--target)))
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/driver"
         `(,@target ,@fields)
         (lambda (status json)
           (emacs-os-commander--driver-set buffer status json report target))
         (emacs-os-commander--target-as-user-p target))
      (error (funcall report (error-message-string err) t)))))

(defun emacs-os-commander--report-note (text failed)
  "Print TEXT in the commander buffer, as an error when FAILED."
  (emacs-os-commander--note (concat "  " text)
                            (and failed 'emacs-os-commander-error)))

(defun emacs-os-commander--report-message (text failed)
  "Show TEXT in the echo area, as an error when FAILED."
  (message "%s" (if failed (propertize text 'face 'error) text)))

(defun emacs-os-commander--pick (field choices)
  "Read FIELD, `model' or `effort', from CHOICES; nil if it is unchanged."
  (let* ((current (alist-get field (alist-get 'driver choices)))
         (value (if (eq field 'model)
                    (emacs-os-commander--read-model choices)
                  (emacs-os-commander--read-effort choices))))
    (unless (or (string-empty-p value) (equal value current))
      value)))

(defun emacs-os-commander--change (field value report)
  "Set FIELD of the orchestrator to VALUE, or pick it when VALUE is nil.
REPORT shows the outcome; see `emacs-os-commander--set-driver'."
  (let ((value (or value
                   (emacs-os-commander--pick
                    field (emacs-os-commander--driver-choices)))))
    (if value
        (emacs-os-commander--set-driver (list (cons field value)) report)
      (funcall report (format "%s unchanged" (capitalize (symbol-name field)))
               nil))))

;;;###autoload
(defun emacs-os-commander-set-model (&optional model)
  "Set the orchestrator's MODEL from its next turn.
Interactively, pick it with completion; any name the driver knows
works, not only the ones listed."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--change 'model model
                                #'emacs-os-commander--report-message)))

;;;###autoload
(defun emacs-os-commander-set-effort (&optional effort)
  "Set the orchestrator's EFFORT from its next turn.
Interactively, pick it with completion from the levels its model has."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--change 'effort effort
                                #'emacs-os-commander--report-message)))

;;;; Compacting the context

(defun emacs-os-commander--compact-text (status json &optional target)
  "Return the line for a compaction answered with STATUS and JSON.
TARGET is the alist the request named, or nil for the one named now."
  (cond
   ((eql status 200)
    (cond ((not (alist-get 'compacted json)) "Nothing to compact.")
          ((equal (alist-get 'applies json) "next_turn")
           "Compacted from the next turn.")
          (t "Compacted.")))
   ((emacs-os-commander--old-workbench-p
     status json (emacs-os-commander--target-as-user-p target))
    "This Workbench cannot compact yet")
   (t (emacs-os-commander--error-text
       status json (emacs-os-commander--target-as-user-p target) target))))

(defun emacs-os-commander--compact (instructions report)
  "Ask the chat to compact the orchestrator's context, then call REPORT.
INSTRUCTIONS, a string or nil, says what the summary must keep; it is
sent as the request's `instructions' unless it is nil or empty.  REPORT
is called in the commander buffer with a line and non-nil when it
failed.  A sandboxed conversation's compaction takes no instructions
(Workbench answers 400 `bad_instructions'): refused here first."
  (let ((buffer (current-buffer))
        (target (emacs-os-commander--target)))
    (if (and emacs-os-commander--sandbox
             instructions (not (string-empty-p instructions)))
        (funcall report "A sandboxed conversation compacts without instructions: /compact alone" t)
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/compact"
         (append target
                 (and instructions (not (string-empty-p instructions))
                      `((instructions . ,instructions))))
         (lambda (status json)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (funcall report
                        (emacs-os-commander--compact-text status json target)
                        (not (eql status 200))))))
         (emacs-os-commander--target-as-user-p target))
      (error (funcall report (error-message-string err) t))))))

;;;###autoload
(defun emacs-os-commander-compact (&optional instructions)
  "Compact the orchestrator's context, so a long conversation goes on.
Workbench's chat compacts it now, or from its next turn while one
runs; the answer is shown in the echo area.  INSTRUCTIONS, when
non-nil, says what the summary must keep; interactively, with a
prefix argument, ask for them."
  (interactive
   (list (and current-prefix-arg (read-string "Keep in the summary: "))))
  (let ((instructions (and instructions
                           (not (string-blank-p instructions))
                           (string-trim instructions))))
    (with-current-buffer (emacs-os-commander-buffer)
      (emacs-os-commander--compact instructions
                                   #'emacs-os-commander--report-message))))

;;;; Questions and permission prompts

;; With a delegate token the commander answers, as you, the questions
;; and permission prompts of this directory's conversation.  Workbench's
;; state lists them as `asks' (only while its Web app row, Answer
;; prompts here, is on) and POST /api/v1/ask answers one.  An agent
;; token never sees them, so a second event stream, under the delegate
;; token, keeps the list current: each new prompt is noted once in the
;; buffer, never in an unasked minibuffer, and /answer answers it.

(defvar-local emacs-os-commander--asks nil
  "Open prompts of this directory's conversation, as Workbench lists them.")

(defvar-local emacs-os-commander--asks-seen nil
  "Ids of the open prompts already noted in the buffer.")

(defvar-local emacs-os-commander--asks-stream nil
  "Network process of the delegate token's event stream, or nil.")

(defvar-local emacs-os-commander--asks-threads nil
  "The state's `threads' as the delegate token's stream last gave them.
A patch carries `threads' only when they change, so a patch's prompts
are matched against these.")

(defvar-local emacs-os-commander--asks-stream-delay 1
  "Seconds before the delegate token's stream connects again.")

(defvar-local emacs-os-commander--waiting-noted-flag nil
  "Non-nil means the note that the orchestrator waits on you is shown.")

(defconst emacs-os-commander--ask-width 100
  "Longest summary of a prompt, in columns, in notes and the minibuffer.")

(defun emacs-os-commander--same-directory-p (a b)
  "Return t if A and B name the same directory, symlinks resolved."
  (and (stringp a) (stringp b)
       (string-equal (directory-file-name (file-truename (expand-file-name a)))
                     (directory-file-name (file-truename (expand-file-name b))))))

(defun emacs-os-commander--ask-here-p (ask threads)
  "Return t if ASK is a prompt of this directory's conversation.
THREADS is the state's `threads', which names each conversation's
project while two or more can take a message, or one runs headless.
Otherwise only ASK's `where', the project's name without its
directory, tells."
  (let* ((thread (alist-get 'thread ask))
         (row (and thread
                   (seq-find (lambda (th) (equal (alist-get 'thread th) thread))
                             threads))))
    (if row
        (emacs-os-commander--same-directory-p (alist-get 'repo row)
                                              emacs-os-commander-directory)
      (equal (alist-get 'where ask)
             (file-name-nondirectory
              (directory-file-name
               (expand-file-name emacs-os-commander-directory)))))))

(defun emacs-os-commander--asks-of (state &optional threads)
  "Return the open prompts of this directory in STATE, or `off'.
STATE is Workbench's state, which carries `asks' only while answering
prompts outside the terminal is on, or a patch that carries them.
THREADS, when non-nil, is the state's `threads' to match them against,
in place of STATE's own."
  (if (not (assq 'asks state))
      'off
    (let ((threads (or threads (alist-get 'threads state))))
      (seq-filter (lambda (ask)
                    (and (equal (alist-get 'state ask) "open")
                         (emacs-os-commander--ask-here-p ask threads)))
                  (alist-get 'asks state)))))

(defun emacs-os-commander--question-p (ask)
  "Return t if ASK is a question rather than a permission prompt."
  (equal (alist-get 'ask ask) "question"))

(defun emacs-os-commander--ask-lines (ask)
  "Return the lines that describe ASK: its tool and text, or its questions."
  (if (emacs-os-commander--question-p ask)
      (or (mapcar (lambda (q)
                    (string-join (delq nil (mapcar (lambda (key)
                                                     (let ((s (alist-get key q)))
                                                       (and s (not (string-empty-p s)) s)))
                                                   '(header question)))
                                 ": "))
                  (alist-get 'questions ask))
          (split-string (or (alist-get 'text ask) "") "\n"))
    (let ((lines (split-string (string-trim (or (alist-get 'text ask) "")) "\n")))
      (cons (string-join (delq nil (list (alist-get 'tool ask) (car lines))) " ")
            (cdr lines)))))

(defun emacs-os-commander--ask-summary (ask)
  "Return a one-line summary of ASK, such as \"Permission: Bash ls\"."
  (truncate-string-to-width
   (concat (if (emacs-os-commander--question-p ask) "Question: " "Permission: ")
           (car (emacs-os-commander--ask-lines ask)))
   emacs-os-commander--ask-width nil nil "…"))

(defun emacs-os-commander--ask-note (ask)
  "Return the note that announces ASK in the buffer.
It shows the whole text: allowing a prompt allows what it says."
  (let ((closes (alist-get 'closes ask)))
    (concat (emacs-os-commander--ask-summary ask)
            (if (and (alist-get 'headless ask) (numberp closes))
                (format-time-string " (closes %H:%M)" (seconds-to-time closes))
              "")
            " -- /answer"
            (mapconcat (lambda (line) (concat "\n    " line))
                       (cdr (emacs-os-commander--ask-lines ask))
                       ""))))

(defun emacs-os-commander--asks-update (asks)
  "Record ASKS, this directory's open prompts or `off'; note new ones."
  (let ((asks (and (listp asks) asks)))
    (setq emacs-os-commander--asks asks)
    (dolist (ask asks)
      (let ((id (alist-get 'id ask)))
        (unless (member id emacs-os-commander--asks-seen)
          (push id emacs-os-commander--asks-seen)
          (emacs-os-commander--note (emacs-os-commander--ask-note ask) 'warning)
          (emacs-os-commander--notify-unseen
           (emacs-os-commander--ask-summary ask)))))
    ;; Answered, settled and gone prompts leave the list, and their ids.
    (setq emacs-os-commander--asks-seen
          (seq-filter (lambda (id)
                        (seq-find (lambda (ask) (equal (alist-get 'id ask) id)) asks))
                      emacs-os-commander--asks-seen))
    (force-mode-line-update)))

(defun emacs-os-commander--asks-header (&optional short)
  "Return the header line's count of prompts waiting on you, or \"\".
SHORT means the count alone."
  (if emacs-os-commander--asks
      (propertize (format (if short "   ? %d" "   ? %d to answer: /answer")
                          (length emacs-os-commander--asks))
                  'face 'warning
                  'help-echo "Prompts waiting on you: /answer")
    ""))

;;;;; The delegate token's stream

(defun emacs-os-commander--sse-json (event)
  "Return (TYPE . JSON) for EVENT, a raw `state', `patch' or `activity'.
TYPE is the event's name; JSON its data, an alist.  Return nil for any
other event, or for data that is not a JSON object."
  (let (type data)
    (dolist (line (split-string event "\n"))
      (cond ((string-prefix-p "event:" line)
             (setq type (string-trim (substring line 6))))
            ((string-prefix-p "data:" line)
             (setq data (concat (and data (concat data "\n"))
                                (string-trim-left (substring line 5)))))))
    (let ((json (and (member type '("state" "patch" "activity")) data
                     (ignore-errors
                       (json-parse-string data :object-type 'alist
                                          :array-type 'list :null-object nil
                                          :false-object nil)))))
      (and (consp json) (cons type json)))))

(defun emacs-os-commander--asks-stream-event (buffer event)
  "Apply EVENT, a raw event of the delegate token's stream, to BUFFER.
A `state' is whole: without `asks', answering prompts here is off.  A
patch carries a field other than the messages only when it changes,
whole: without `asks', the prompts are as they were.  An `activity'
event tells what a conversation the commander picked is doing."
  (pcase-let ((`(,type . ,json) (emacs-os-commander--sse-json event)))
    (when (and json (buffer-live-p buffer))
      (with-current-buffer buffer
        (setq emacs-os-commander--asks-stream-delay 1)
        (cond
         ((equal type "activity")
          (emacs-os-commander--activity-event json))
         ((equal type "state")
          (setq emacs-os-commander--asks-threads (alist-get 'threads json))
          (emacs-os-commander--asks-update
           (emacs-os-commander--asks-of json emacs-os-commander--asks-threads)))
         (t
          (when (assq 'threads json)
            (setq emacs-os-commander--asks-threads (alist-get 'threads json)))
          (when (assq 'asks json)
            (emacs-os-commander--asks-update
             (emacs-os-commander--asks-of
              json emacs-os-commander--asks-threads)))))))))

(defun emacs-os-commander--asks-stream-sentinel (proc event)
  "Send the request once PROC connects; reconnect when it ends.
PROC is the delegate token's stream; EVENT is the process event string."
  (let ((buffer (process-get proc 'emacs-os-commander-buffer)))
    (cond
     ((string-prefix-p "open" event)
      (emacs-os-commander--stream-sentinel proc event))
     ((and (not (process-live-p proc)) (buffer-live-p buffer))
      (with-current-buffer buffer
        (when (eq emacs-os-commander--asks-stream proc)
          (setq emacs-os-commander--asks-stream nil)
          (run-at-time emacs-os-commander--asks-stream-delay nil
                       #'emacs-os-commander--asks-stream-open buffer)
          (setq emacs-os-commander--asks-stream-delay
                (min emacs-os-commander--stream-max-delay
                     (* 2 emacs-os-commander--asks-stream-delay)))))))))

(defun emacs-os-commander--asks-stream-open (buffer)
  "Connect BUFFER's stream under the delegate token, if there is one.
Workbench lists the prompts only to a token that speaks as you."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless (process-live-p emacs-os-commander--asks-stream)
        (let* ((token (and (emacs-os-commander--user-token-p)
                           (ignore-errors (emacs-os-commander--token t))))
               (proc (and token
                          (emacs-os-commander--connect
                           "emacs-os-commander-asks"
                           #'emacs-os-commander--asks-stream-sentinel))))
          (when proc
            (process-put proc 'emacs-os-commander-buffer buffer)
            (process-put proc 'emacs-os-commander-token token)
            (process-put proc 'emacs-os-commander-on-event
                         #'emacs-os-commander--asks-stream-event)
            (setq emacs-os-commander--asks-stream proc)))))))

(defun emacs-os-commander--asks-stream-close ()
  "Close the current buffer's delegate token stream for good."
  (let ((proc emacs-os-commander--asks-stream))
    (setq emacs-os-commander--asks-stream nil)
    (when (processp proc)
      (delete-process proc))))

;;;;; Answering

(defun emacs-os-commander--delegate-error (status json)
  "Return a line describing a failed delegate request with STATUS and JSON."
  (emacs-os-commander--error-text status json t))

(defun emacs-os-commander--fetch-asks ()
  "Return the open prompts of this directory's conversation, read now.
Signal a `user-error' when Workbench cannot list them."
  (pcase-let ((`(,status . ,json)
               (emacs-os-commander--request-now "/api/v1/state" t)))
    (unless (eql status 200)
      (user-error "%s" (emacs-os-commander--delegate-error status json)))
    (setq emacs-os-commander--asks-threads (alist-get 'threads json))
    (let ((asks (emacs-os-commander--asks-of json)))
      (when (eq asks 'off)
        (emacs-os-commander--asks-update nil)
        (user-error "This Workbench cannot answer prompts from here yet: it takes workbench 2.6.3 with Answer prompts here on (wb server answers on); or in its terminal: %s"
                    (emacs-os-commander--attach-command)))
      (emacs-os-commander--asks-update asks)
      asks)))

(defun emacs-os-commander--read-ask (asks)
  "Return the prompt of ASKS to answer, picked when there are several."
  (if (null (cdr asks))
      (car asks)
    (let* ((n 0)
           (choices (mapcar (lambda (ask)
                              (cons (format "%d. %s" (setq n (1+ n))
                                            (emacs-os-commander--ask-summary ask))
                                    ask))
                            asks)))
      (cdr (assoc (completing-read "Answer which prompt? " choices nil t)
                  choices)))))

(defconst emacs-os-commander--ask-buffer-name "*emacs-os commander prompt*"
  "Name of the buffer that shows a permission prompt's whole text.")

(defun emacs-os-commander--ask-whole-p (ask)
  "Return t if the summary of ASK shows its whole text."
  (let ((lines (emacs-os-commander--ask-lines ask)))
    (and (null (cdr lines))
         (equal (emacs-os-commander--ask-summary ask)
                (concat (if (emacs-os-commander--question-p ask)
                            "Question: "
                          "Permission: ")
                        (car lines))))))

(defun emacs-os-commander--show-ask (ask)
  "Show the whole text of ASK in a window; return the window, or nil.
Nil when the prompt's summary shows it all.  Allowing a prompt allows
what it says, so the whole of it shows while you answer, wherever you
answer from."
  (unless (emacs-os-commander--ask-whole-p ask)
    (let ((buffer (get-buffer-create emacs-os-commander--ask-buffer-name)))
      (with-current-buffer buffer
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (if (emacs-os-commander--question-p ask)
                      "Question"
                    "Permission")
                  " -- the whole text:\n\n"
                  (string-join (emacs-os-commander--ask-lines ask) "\n")
                  "\n"))
        (goto-char (point-min))
        (special-mode))
      (ignore-errors
        (display-buffer buffer '(nil (inhibit-same-window . t)))))))

(defun emacs-os-commander--read-permission (ask)
  "Read the answer to permission ASK; return its `reply', once or reject.
The whole text of ASK shows meanwhile.  Reject comes first and is the
default, so a stray RET rejects.  A prompt Workbench cut for length can
only be rejected from here."
  (let* ((cut (alist-get 'cut ask))
         (window (emacs-os-commander--show-ask ask))
         (choice
          (unwind-protect
              (completing-read
               (format-prompt "%s -- %s" "reject"
                              (emacs-os-commander--ask-summary ask)
                              (if cut
                                  "too long to allow from here"
                                "allow once or reject"))
               (if cut '("reject") '("reject" "allow once"))
               nil t nil nil "reject")
            (when (window-live-p window)
              (quit-restore-window window 'bury)))))
    (pcase choice
      ("allow once" "once")
      ("reject" "reject")
      (_ (user-error "No answer given")))))

(defun emacs-os-commander--read-question (question)
  "Read the answer to QUESTION, one of a prompt's; return a list of strings.
The list holds the options picked, or text typed where QUESTION takes
its own answer; several only where it takes several."
  (let* ((options (alist-get 'options question))
         (labels (mapcar (lambda (o) (alist-get 'label o)) options))
         (strict (not (alist-get 'custom question)))
         (title (string-join
                 (delq nil (mapcar (lambda (key)
                                     (let ((s (alist-get key question)))
                                       (and s (not (string-empty-p s)) s)))
                                   '(header question)))
                 ": "))
         (completion-extra-properties
          (list :annotation-function
                (lambda (label)
                  (let ((d (alist-get 'description
                                      (seq-find (lambda (o) (equal (alist-get 'label o) label))
                                                options))))
                    (if d (propertize (concat "  " d) 'face 'completions-annotations) ""))))))
    (let ((values
           (if (alist-get 'multiple question)
               (completing-read-multiple
                (format-prompt "%s (several, comma between)" nil title)
                labels nil strict)
             (list (completing-read (format-prompt "%s" nil title)
                                    labels nil strict)))))
      (setq values (seq-remove #'string-blank-p values))
      (unless values
        (user-error "No answer given"))
      values)))

(defun emacs-os-commander--read-dismiss (ask)
  "Return non-nil if question ASK is to be dismissed rather than answered.
A question without questions can only be dismissed, so dismiss is
then the only choice offered."
  (let* ((none (null (alist-get 'questions ask)))
         (choice (completing-read
                  (format-prompt "%s -- %s" (if none "dismiss" "answer")
                                 (emacs-os-commander--ask-summary ask)
                                 (if none "nothing to answer, dismiss"
                                   "answer or dismiss"))
                  (if none '("dismiss") '("answer" "dismiss"))
                  nil t nil nil (if none "dismiss" "answer"))))
    (pcase choice
      ("answer" nil)
      ("dismiss" t)
      (_ (user-error "No answer given")))))

(defun emacs-os-commander--read-answer (ask)
  "Read the answer to ASK; return (BODY . SAID).
BODY is the request to POST /api/v1/ask; SAID tells what is being
answered.  A question may be dismissed, which rejects it."
  (let ((id (alist-get 'id ask)))
    (cond
     ((and (emacs-os-commander--question-p ask)
           (emacs-os-commander--read-dismiss ask))
      (cons `((id . ,id) (reply . "reject")) "Dismissing"))
     ((emacs-os-commander--question-p ask)
      (let ((answers (mapcar #'emacs-os-commander--read-question
                             (alist-get 'questions ask))))
        (cons `((id . ,id) (answers . ,(vconcat (mapcar #'vconcat answers))))
              (format "Answering %s"
                      (mapconcat (lambda (a) (string-join a ", ")) answers "; ")))))
     (t
      (let ((reply (emacs-os-commander--read-permission ask)))
        (cons `((id . ,id) (reply . ,reply))
              (if (equal reply "once") "Allowing once" "Rejecting")))))))

(defun emacs-os-commander--answer-error (status json)
  "Return a line describing a refused answer with STATUS and JSON."
  (let ((how (alist-get 'how json))
        (text (alist-get 'error json)))
    (cond
     ((emacs-os-commander--old-workbench-p status json t)
      "That prompt is gone, or this Workbench cannot answer prompts yet")
     ;; Too late, too long to allow from here, already answered: the
     ;; chat's own line says it best.
     ((and (eql status 409) text)
      (if (and how (not (member (alist-get 'code json) '("too_late" "too_long"))))
          (format "%s (%s)" text how)
        text))
     (t (emacs-os-commander--delegate-error status json)))))

(defun emacs-os-commander--post-answer (ask body said report)
  "Send BODY, the answer to ASK, and call REPORT with how it went.
SAID tells what is being answered.  REPORT is called in the commander
buffer with a line and non-nil when it failed.  Workbench takes the
answer and passes it on (the card is `answering'); how it settles
comes in later patches."
  (let ((buffer (current-buffer))
        (summary (emacs-os-commander--ask-summary ask)))
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/ask" body
         (lambda (status json)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (if (not (eql status 200))
                   (funcall report (emacs-os-commander--answer-error status json) t)
                 (setq emacs-os-commander--asks
                       (seq-remove (lambda (a) (equal (alist-get 'id a) (alist-get 'id ask)))
                                   emacs-os-commander--asks))
                 (force-mode-line-update)
                 (funcall report (format "%s: %s" said summary) nil)))))
         t)
      (error (funcall report (error-message-string err) t)))))

(defun emacs-os-commander--answer (report)
  "Answer an open prompt of this directory's conversation as you.
Read the prompts now, pick one when there are several, read the answer
and send it.  REPORT is called in the commander buffer with a line and
non-nil when it failed.  Refused while emacs-os-mcp drives Emacs,
before the prompts and after them: see `emacs-os-commander--check-owner'."
  (emacs-os-commander--check-owner "answer a prompt")
  (condition-case err
      (emacs-os-commander--token t)
    (user-error
     (user-error "%s; or answer in its terminal: %s"
                 (error-message-string err) (emacs-os-commander--attach-command))))
  (emacs-os-commander--asks-stream-open (current-buffer))
  (let ((asks (emacs-os-commander--fetch-asks)))
    (if (null asks)
        (funcall report "Nothing waits on you here" nil)
      (let* ((ask (emacs-os-commander--read-ask asks))
             (answer (emacs-os-commander--read-answer ask)))
        (emacs-os-commander--check-owner "answer a prompt")
        (emacs-os-commander--post-answer ask (car answer) (cdr answer) report)))))

(defun emacs-os-commander--waiting-on-user (waiting replies)
  "Say once that the orchestrator waits on you, while WAITING.
REPLIES non-nil means replies came with it, which speak for themselves.
With a delegate token the prompt's own note, or /answer, does."
  (cond
   ((not waiting)
    (setq emacs-os-commander--waiting-noted-flag nil))
   ((or replies emacs-os-commander--waiting-noted-flag))
   (t
    (setq emacs-os-commander--waiting-noted-flag t)
    (emacs-os-commander--notify-unseen
     "The orchestrator waits on you: a question in its terminal" nil t)
    (cond
     ((not (emacs-os-commander--user-token-p))
      (emacs-os-commander--note
       (format "  Waiting on you in the orchestrator's terminal: %s (with a delegate token, /answer answers here)"
               (emacs-os-commander--attach-command))))
     (emacs-os-commander--asks)          ; Already noted.
     (t
      (emacs-os-commander--asks-stream-open (current-buffer))
      (emacs-os-commander--note
       (format "  Waiting on you: /answer, or in its terminal: %s"
               (emacs-os-commander--attach-command))))))))

;;;###autoload
(defun emacs-os-commander-answer ()
  "Answer the orchestrator's question or permission prompt as you.
Only this directory's conversation, and only with a delegate token
\(see `emacs-os-commander-user-token-login'): Workbench keeps prompts
from agent tokens.  A permission is allowed once or rejected; a
question takes its options, or your own text where it allows it.
Refused while an emacs-os-mcp tool call drives Emacs: only you answer."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--answer #'emacs-os-commander--report-message)))

;;;; Unseen replies

;; Replies and errors keep coming while the commander is hidden (say by
;; `emacs-os-commander-toggle').  Each one counts as unseen until the
;; buffer shows in a window again; the count sits in every mode line,
;; through `global-mode-string', and may raise a desktop notification.
;; The buffer's own `window-buffer-change-functions' clears it.

(defcustom emacs-os-commander-notify 'mode-line
  "How to tell of replies that arrive while the commander is hidden.
`mode-line' shows their count in every mode line (click it to show
the commander), `desktop' raises a desktop notification, when Emacs
has D-Bus, `both' does both, and nil does neither.  Errors count
too."
  :type '(choice (const :tag "Count in the mode line" mode-line)
                 (const :tag "Desktop notification" desktop)
                 (const :tag "Both" both)
                 (const :tag "Neither" nil)))

(defvar emacs-os-commander--unseen 0
  "Number of items that arrived while the commander was hidden.")

(defvar emacs-os-commander--unseen-last nil
  "One line of the last unseen item, or nil.")

(defvar emacs-os-commander--unseen-failed nil
  "Non-nil means an error is among the unseen items.")

(defvar emacs-os-commander--unseen-notification nil
  "Id of the desktop notification about the unseen items, or nil.")

(defvar emacs-os-commander--unseen-mode-line
  '(:eval (emacs-os-commander--unseen-indicator))
  "Mode line construct of the unseen count, put in `global-mode-string'.")
(put 'emacs-os-commander--unseen-mode-line 'risky-local-variable t)

(defvar emacs-os-commander--unseen-map
  (make-mode-line-mouse-map 'mouse-1 #'emacs-os-commander-show-unseen)
  "Keymap of the unseen count in the mode line.")

(declare-function notifications-notify "notifications" (&rest params))
(declare-function notifications-close-notification "notifications"
                  (id &optional bus))

(defun emacs-os-commander--notify-by-p (way)
  "Return t if `emacs-os-commander-notify' asks for WAY.
WAY is `mode-line' or `desktop'."
  (and (memq emacs-os-commander-notify (list way 'both)) t))

(defun emacs-os-commander--visible-p ()
  "Return t if the commander buffer shows in a window of a visible frame."
  (let ((buffer (if (derived-mode-p 'emacs-os-commander-mode)
                    (current-buffer)
                  (get-buffer emacs-os-commander-buffer-name))))
    (and buffer
         (get-buffer-window-list buffer nil 'visible)
         t)))

(defun emacs-os-commander--unseen-line (text)
  "Return the first line of TEXT, trimmed and shortened for a hint."
  (truncate-string-to-width
   (car (split-string (string-trim (or text "")) "\n")) 80 nil nil t))

(defun emacs-os-commander--unseen-indicator ()
  "Return the mode line text of the unseen count, or nil when none."
  (when (and (> emacs-os-commander--unseen 0)
             (emacs-os-commander--notify-by-p 'mode-line))
    (concat
     " "
     (propertize (format "◆ %d" emacs-os-commander--unseen)
                 'face (if emacs-os-commander--unseen-failed
                           'emacs-os-commander-error
                         'emacs-os-commander-accent)
                 'mouse-face 'mode-line-highlight
                 'local-map emacs-os-commander--unseen-map
                 'help-echo (format "%d unseen in the emacs-os commander; last: %s\nmouse-1: show it"
                                    emacs-os-commander--unseen
                                    emacs-os-commander--unseen-last))
     " ")))

(defun emacs-os-commander--markup-escape (text)
  "Return TEXT with the characters that notification markup uses escaped."
  (replace-regexp-in-string
   "[&<>]" (lambda (c) (pcase c ("&" "&amp;") ("<" "&lt;") (_ "&gt;")))
   text t t))

(defun emacs-os-commander--notification-action (_id _key)
  "Raise Emacs and show the commander: its desktop notification was clicked."
  (ignore-errors (select-frame-set-input-focus (selected-frame)))
  (emacs-os-commander-show-unseen))

(defun emacs-os-commander--notification-closed (id _reason)
  "Forget the desktop notification ID, closed by its server or the user."
  (when (eql id emacs-os-commander--unseen-notification)
    (setq emacs-os-commander--unseen-notification nil)))

(defun emacs-os-commander--notify-desktop (text)
  "Raise the desktop notification about the unseen items, ending in TEXT.
It replaces the one raised before, so one notification shows the
count.  Do nothing when Emacs has no D-Bus."
  (when (and (featurep 'dbusbind) (require 'notifications nil t))
    (condition-case err
        (setq emacs-os-commander--unseen-notification
              (notifications-notify
               :title (format "emacs-os commander: %d unseen"
                              emacs-os-commander--unseen)
               :body (emacs-os-commander--markup-escape
                      (truncate-string-to-width (string-trim text) 300 nil nil t))
               :replaces-id emacs-os-commander--unseen-notification
               :actions '("default" "Show the commander")
               :on-action #'emacs-os-commander--notification-action
               :on-close #'emacs-os-commander--notification-closed))
      (error (message "No desktop notification: %s" (error-message-string err))))))

(defun emacs-os-commander--notify-unseen (text &optional failed once)
  "Count TEXT as unseen unless the commander buffer is visible.
For replies, errors and anything else the owner should not miss while
the commander is hidden.  FAILED non-nil marks TEXT as an error.  ONCE
non-nil skips TEXT when it repeats the last unseen item, as a retried
error does.  Return t if TEXT was counted."
  (when emacs-os-commander--sandbox
    ;; Text of a sandboxed agent never leaves its buffer for a tooltip
    ;; or a notification: a fixed line says that something came.
    (setq text (format (if failed "an error in sandbox: %s"
                         "a reply from sandbox: %s")
                       emacs-os-commander--sandbox)))
  (let ((line (emacs-os-commander--unseen-line text)))
    (when (and emacs-os-commander-notify
               (not (emacs-os-commander--visible-p))
               (not (and once (> emacs-os-commander--unseen 0)
                         (equal line emacs-os-commander--unseen-last))))
      (setq emacs-os-commander--unseen (1+ emacs-os-commander--unseen)
            emacs-os-commander--unseen-buffer
            (and emacs-os-commander--sandbox (current-buffer))
            emacs-os-commander--unseen-last line
            emacs-os-commander--unseen-failed
            (or failed emacs-os-commander--unseen-failed))
      (force-mode-line-update t)
      (when (emacs-os-commander--notify-by-p 'desktop)
        (emacs-os-commander--notify-desktop (or text "")))
      t)))

(defun emacs-os-commander--unseen-clear ()
  "Forget the unseen items and close their desktop notification."
  (let ((id emacs-os-commander--unseen-notification)
        (count emacs-os-commander--unseen))
    (setq emacs-os-commander--unseen-buffer nil
          emacs-os-commander--unseen 0
          emacs-os-commander--unseen-last nil
          emacs-os-commander--unseen-failed nil
          emacs-os-commander--unseen-notification nil)
    (when (and id (fboundp 'notifications-close-notification))
      (ignore-errors (notifications-close-notification id)))
    (when (> count 0)
      (force-mode-line-update t))))

(defun emacs-os-commander--seen (window)
  "Clear the unseen count when WINDOW shows the buffer it is about.
That is the sandbox buffer whose reply came last, else the commander's
own.  For each commander buffer's `window-buffer-change-functions'."
  (when (and (> emacs-os-commander--unseen 0)
             (window-live-p window)
             (eq (window-buffer window) (current-buffer))
             (eq (current-buffer)
                 (if (buffer-live-p emacs-os-commander--unseen-buffer)
                     emacs-os-commander--unseen-buffer
                   (get-buffer emacs-os-commander-buffer-name)))
             (eq (frame-visible-p (window-frame window)) t))
    (emacs-os-commander--unseen-clear)))

(defun emacs-os-commander--unseen-install ()
  "Put the unseen count in every mode line; clear it when shown.
Call in the commander buffer."
  (add-hook 'window-buffer-change-functions #'emacs-os-commander--seen nil t)
  (let ((entry 'emacs-os-commander--unseen-mode-line)
        (old global-mode-string))
    (unless (and (consp old) (memq entry old))
      ;; A list whose car is a string or a list is a plain list of
      ;; constructs: append to it.  One whose car is a symbol (a
      ;; conditional, :eval, :propertize) or a number is one construct;
      ;; keep that, or a non-list, whole as an element of a new list.
      (setq global-mode-string
            (if (and (consp old) (or (stringp (car old)) (consp (car old))))
                (append old (list entry))
              (delq nil (list "" old entry)))))))

(defun emacs-os-commander--unseen-uninstall ()
  "Take the unseen count out of the mode lines and forget it."
  (when (consp global-mode-string)
    (setq global-mode-string
          (delq 'emacs-os-commander--unseen-mode-line global-mode-string)))
  (emacs-os-commander--unseen-clear))

(defun emacs-os-commander-show-unseen (&optional event)
  "Show the commander, where the unseen replies wait, and clear their count.
EVENT is a click on the count in a mode line: the commander shows in
the window clicked."
  (interactive (list (and (mouse-event-p last-nonmenu-event)
                          last-nonmenu-event)))
  (let ((clicked (and event (posn-window (event-start event)))))
    (when (window-live-p clicked)
      (select-window clicked)))
  (let* ((buffer (if (buffer-live-p emacs-os-commander--unseen-buffer)
                     emacs-os-commander--unseen-buffer
                   (emacs-os-commander-buffer)))
         (window (get-buffer-window buffer 'visible)))
    (cond (window (select-window window))
          ((buffer-local-value 'emacs-os-commander--sandbox buffer)
           (pop-to-buffer-same-window buffer))
          (t (emacs-os-commander))))
  (emacs-os-commander--unseen-clear))

;;;; Emacs context

;; A region, a buffer or a file sent with a request.  Text that fits
;; `emacs-os-commander-inline-limit' goes in the message, in a fenced
;; block; longer text and files are stored first with PUT
;; /api/v1/upload/<id>, and the send names them in its `files' (the
;; driver gets each one's saved path).  The request then goes through
;; comint like a typed line, so it enters the history and its replies
;; come as any others.

(defcustom emacs-os-commander-inline-limit 4000
  "Most characters of a request sent with its text inline.
A region or buffer whose request would be longer is uploaded and
attached as a file instead.  Workbench takes at most 8000 characters
in one message, so a larger value counts as 8000."
  :type 'natnum)

(defcustom emacs-os-commander-fence-languages
  '((emacs-lisp-mode . "elisp")
    (lisp-interaction-mode . "elisp")
    (c++-mode . "cpp")
    (js-mode . "javascript")
    (fundamental-mode . ""))
  "Language names of the fenced blocks sent, by major mode.
A mode not listed is named after itself, less \"-ts\" and \"-mode\"."
  :type '(alist :key-type symbol :value-type string))

(defconst emacs-os-commander--message-limit 8000
  "Most characters Workbench takes in one message.")

(defvar emacs-os-commander--ask-history nil
  "Minibuffer history of the requests sent with Emacs context.")

(declare-function mailcap-extension-to-mime "mailcap" (extn))

(defun emacs-os-commander--read-instruction (prompt)
  "Read the request to send with some context, prompting with PROMPT."
  (string-trim (read-string prompt nil 'emacs-os-commander--ask-history)))

(defun emacs-os-commander--fence-language ()
  "Return the language name of the current buffer's fenced blocks."
  (or (alist-get major-mode emacs-os-commander-fence-languages)
      (replace-regexp-in-string "\\(?:-ts\\)?-mode\\'" ""
                                (symbol-name major-mode))))

(defun emacs-os-commander--fence (text language)
  "Return TEXT in a fenced block of LANGUAGE.
The fence is longer than any run of backticks in TEXT."
  (let ((longest 2)
        (start 0))
    (while (string-match "`+" text start)
      (setq longest (max longest (- (match-end 0) (match-beginning 0)))
            start (match-end 0)))
    (let ((fence (make-string (1+ longest) ?`)))
      (concat fence language "\n" text
              (if (string-suffix-p "\n" text) "" "\n")
              fence))))

(defun emacs-os-commander--upload-name (name &optional suffix)
  "Return NAME made a plain upload name, with SUFFIX before its extension.
Workbench refuses a name that is a path; one without an extension
gets \".txt\"."
  (let* ((base (replace-regexp-in-string "[^[:alnum:]._-]+" "_"
                                         (file-name-nondirectory name)))
         (base (string-trim base "[_.]+" "_+"))
         (base (if (string-empty-p base) "text" base))
         (ext (or (file-name-extension base t) "")))
    (concat (file-name-sans-extension base) suffix
            (if (string-empty-p ext) ".txt" ext))))

(defun emacs-os-commander--line (instruction label)
  "Return the input line for INSTRUCTION about LABEL, as history keeps it."
  (concat instruction (if (string-empty-p instruction) "" "  ")
          "[" label "]"))

(defun emacs-os-commander--message (instruction context)
  "Return the message of INSTRUCTION followed by CONTEXT."
  (if (string-empty-p instruction)
      context
    (concat instruction "\n\n" context)))

(defun emacs-os-commander--text-request (instruction label what text name)
  "Return the request for INSTRUCTION about TEXT: (LINE MESSAGE UPLOAD).
LABEL names TEXT on the input line LINE, as \"region foo.el:3-9\";
WHAT describes it in MESSAGE, as \"~/foo.el, lines 3-9\".  TEXT goes
in MESSAGE in a fenced block when the whole fits
`emacs-os-commander-inline-limit'; else UPLOAD is (NAME TYPE BYTES),
TEXT stored as the file NAME, and MESSAGE says it is attached."
  (let ((inline (emacs-os-commander--message
                 instruction
                 (format "From %s:\n%s" what
                         (emacs-os-commander--fence
                          text (emacs-os-commander--fence-language))))))
    (if (<= (length inline) (min emacs-os-commander-inline-limit
                                 emacs-os-commander--message-limit))
        (list (emacs-os-commander--line instruction label) inline nil)
      (list (emacs-os-commander--line instruction (concat label ", attached"))
            (emacs-os-commander--message
             instruction (format "%s is attached as %s." what name))
            (list name "text/plain; charset=utf-8"
                  (encode-coding-string text 'utf-8))))))

(defun emacs-os-commander--upload-error (status json)
  "Return a line describing a failed upload with STATUS and JSON."
  (if (emacs-os-commander--old-workbench-p status json)
      "This Workbench cannot take uploads yet"
    (emacs-os-commander--error-text status json)))

(defun emacs-os-commander--upload (upload callback)
  "Store UPLOAD, a list (NAME TYPE BYTES), in Workbench's uploads.
BYTES is a unibyte string.  CALLBACK gets the upload's id, or nil and
a line saying why it was not stored."
  (pcase-let ((`(,name ,type ,bytes) upload)
              (id (format "cc-%x-%08x" (floor (float-time))
                          (random #x100000000)))
              (called nil))
    (condition-case err
        (let ((url-request-method "PUT")
              ;; Unibyte headers, or url.el refuses the binary body.
              ;; Always the agent token: Workbench lets it store
              ;; uploads, and a send as the user may attach them.
              (url-request-extra-headers
               (append (emacs-os-commander--headers nil)
                       `(("X-File-Name"
                          . ,(encode-coding-string (url-hexify-string name)
                                                   'utf-8))
                         ("Content-Type" . ,(encode-coding-string type 'utf-8)))))
              (url-request-data bytes)
              (url-http-attempt-keepalives nil))
          (url-retrieve
           (concat emacs-os-commander-url "/api/v1/upload/" id)
           (lambda (_status)
             (pcase-let ((`(,status . ,json)
                          (emacs-os-commander--parse-response)))
               (kill-buffer (current-buffer))
               (unless called
                 (setq called t)
                 (if (eql status 200)
                     (funcall callback
                              (or (alist-get 'id (alist-get 'upload json)) id))
                   (funcall callback nil
                            (emacs-os-commander--upload-error status json))))))
           nil t t))
      (error (unless called
               (setq called t)
               (funcall callback nil (error-message-string err)))))))

(defun emacs-os-commander--send-attached (message upload)
  "Send MESSAGE to the orchestrator, after storing UPLOAD if non-nil.
UPLOAD is a list (NAME TYPE BYTES); the send attaches it."
  (if (not upload)
      (emacs-os-commander--send message)
    (let ((buffer (current-buffer))
          (generation emacs-os-commander--generation))
      (emacs-os-commander--set-pending 1)
      (setq emacs-os-commander--pending-target
            (list (emacs-os-commander--target) (emacs-os-commander--as-user-p)))
      (emacs-os-commander--upload
       upload
       (lambda (id &optional why)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             ;; A cancel since drops the request, as it drops waits.
             (when (= generation emacs-os-commander--generation)
               (if (not id)
                   (progn
                     (emacs-os-commander--note why 'emacs-os-commander-error)
                     (emacs-os-commander--finish buffer generation))
                 (emacs-os-commander--set-pending -1)
                 (emacs-os-commander--send message (list id)))))))))))

(defun emacs-os-commander--submit (request)
  "Show the commander and send REQUEST, a list (LINE MESSAGE UPLOAD).
LINE goes in as if typed, so it enters the history; the orchestrator
gets MESSAGE, with UPLOAD attached when non-nil.  Input typed but not
sent yet stays at the prompt."
  (pcase-let ((`(,line ,message ,upload) request)
              (buffer (emacs-os-commander-buffer)))
    (pop-to-buffer buffer)
    (with-current-buffer buffer
      (let* ((mark (process-mark (emacs-os-commander--process)))
             (typed (buffer-substring-no-properties mark (point-max)))
             (comint-input-sender
              (lambda (_proc _input)
                (emacs-os-commander--send-attached message upload))))
        (delete-region mark (point-max))
        (goto-char (point-max))
        (insert line)
        (comint-send-input)
        (goto-char (point-max))
        (insert typed)))))

(defun emacs-os-commander--short-name ()
  "Return the current buffer's file name without directory, or its name."
  (if buffer-file-name
      (file-name-nondirectory buffer-file-name)
    (buffer-name)))

(defun emacs-os-commander--long-name ()
  "Return the current buffer's file name, abbreviated, or its name."
  (if buffer-file-name
      (abbreviate-file-name buffer-file-name)
    (format "buffer %s" (buffer-name))))

;;;###autoload
(defun emacs-os-commander-send-region (start end &optional instruction)
  "Ask the orchestrator INSTRUCTION about the text from START to END.
The text goes with its file name, its line numbers and a fenced block
in the major mode's language; past `emacs-os-commander-inline-limit'
it is attached as a file instead.  Interactively, send the region and
read INSTRUCTION in the minibuffer.  The request shows in the
commander like a typed line, and enters its history."
  (interactive
   (if (use-region-p)
       (list (region-beginning) (region-end))
     (user-error "No region: mark the text to send first")))
  (let* ((instruction (or instruction
                          (emacs-os-commander--read-instruction
                           "Ask about region: ")))
         (beg (min start end))
         (fin (max start end))
         (first (line-number-at-pos beg t))
         ;; A region ending at a line's start ends on the line before.
         (last (line-number-at-pos
                (if (and (> fin beg)
                         (save-excursion (goto-char fin) (bolp)))
                    (1- fin)
                  fin)
                t))
         (lines (if (= first last)
                    (number-to-string first)
                  (format "%d-%d" first last)))
         (short (emacs-os-commander--short-name)))
    (when (use-region-p)
      (deactivate-mark))
    (emacs-os-commander--submit
     (emacs-os-commander--text-request
      instruction
      (format "region %s:%s" short lines)
      (format "%s, %s %s" (emacs-os-commander--long-name)
              (if (= first last) "line" "lines") lines)
      (buffer-substring-no-properties beg fin)
      (emacs-os-commander--upload-name short (concat "-" lines))))))

;;;###autoload
(defun emacs-os-commander-send-buffer (&optional instruction)
  "Ask the orchestrator INSTRUCTION about the whole current buffer.
The text goes as by `emacs-os-commander-send-region', unsaved changes
included.  Interactively, read INSTRUCTION in the minibuffer."
  (interactive)
  (let ((instruction (or instruction
                         (emacs-os-commander--read-instruction
                          "Ask about buffer: ")))
        (short (emacs-os-commander--short-name)))
    (emacs-os-commander--submit
     (emacs-os-commander--text-request
      instruction
      (format "buffer %s" short)
      (concat (emacs-os-commander--long-name)
              (if (and buffer-file-name (buffer-modified-p))
                  " (with unsaved changes)"
                ""))
      (save-restriction
        (widen)
        (buffer-substring-no-properties (point-min) (point-max)))
      (emacs-os-commander--upload-name short)))))

(defun emacs-os-commander--upload-limit ()
  "Return the most bytes this Workbench takes in one file, or nil.
Nil when the chat does not say: the upload's own answer tells then."
  (pcase-let* ((`(,status . ,json)
                (emacs-os-commander--request-now "/api/v1/state"))
               (limits (and (eql status 200) (alist-get 'uploads json)))
               (sizes (seq-filter #'natnump
                                  (list (alist-get 'file limits)
                                        (alist-get 'message limits)))))
    (and sizes (apply #'min sizes))))

(defun emacs-os-commander--check-file (file)
  "Signal a `user-error' unless FILE can be attached to a request."
  (unless (and (file-regular-p file) (file-readable-p file))
    (user-error "Cannot attach %s: not a readable file"
                (abbreviate-file-name file)))
  (let ((size (file-attribute-size (file-attributes file)))
        (limit (emacs-os-commander--upload-limit)))
    (when (and limit (> size limit))
      (user-error "File %s is %s; this Workbench takes files up to %s"
                  (file-name-nondirectory file)
                  (file-size-human-readable size nil " " "B")
                  (file-size-human-readable limit nil " " "B")))))

(defun emacs-os-commander--file-type (file)
  "Return the media type of FILE, guessed from its extension."
  (require 'mailcap)
  (let ((ext (file-name-extension file)))
    (or (and ext (mailcap-extension-to-mime ext))
        "application/octet-stream")))

(defun emacs-os-commander--file-bytes (file)
  "Return the contents of FILE as a unibyte string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (buffer-string)))

;;;###autoload
(defun emacs-os-commander-send-file (file &optional instruction)
  "Ask the orchestrator INSTRUCTION about FILE, attached to the request.
Any file the Workbench takes goes, images too.  Interactively, read
FILE, then INSTRUCTION, in the minibuffer."
  (interactive
   (list (read-file-name "Attach file: " nil buffer-file-name t)))
  (let ((file (expand-file-name file)))
    (emacs-os-commander--check-file file)
    (let* ((name (file-name-nondirectory file))
           (instruction (or instruction
                            (emacs-os-commander--read-instruction
                             (format "Ask about %s: " name)))))
      (emacs-os-commander--submit
       (list (emacs-os-commander--line instruction (format "file %s" name))
             (emacs-os-commander--message
              instruction (format "Attached: %s" (abbreviate-file-name file)))
             (list name (emacs-os-commander--file-type file)
                   (emacs-os-commander--file-bytes file)))))))

;;;; A new conversation

;; /new opens a conversation Workbench runs itself (headless) in this
;; directory, the web app's New chat: `GET /api/v1/thread/new' says
;; whether New chat is on and which driver to use, `POST' opens it with
;; the first message.  Both are the user's alone, so they go with the
;; delegate token, as do later sends to it (`emacs-os-commander--thread').

(defcustom emacs-os-commander-new-driver nil
  "Driver of the conversations /new starts, or nil for Workbench's pick.
Workbench picks Claude Code when both drivers can run."
  :type '(choice (const :tag "Workbench's pick" nil)
                 (const :tag "Claude Code" "claude")
                 (const :tag "OpenCode" "opencode")))

(defun emacs-os-commander--new-error (status json &optional driver)
  "Return a line describing a failed new conversation with STATUS and JSON.
DRIVER is the driver it was to run on, or nil before one is known."
  (let ((code (alist-get 'code json)))
    (cond
     ((emacs-os-commander--old-workbench-p status json t)
      "This Workbench cannot start a conversation yet")
     ((equal code "new_chat_off")
      "New chat is off: turn on New chat in Workbench's Settings (under Web app)")
     ((equal code "unknown_project")
      ;; Workbench knows the projects of its live conversations, its
      ;; tasks and commands.json's repos.
      (format "Workbench doesn't know %s as a project: /start the orchestrator there first"
              (abbreviate-file-name emacs-os-commander-directory)))
     ((equal code "driver_unavailable")
      (format "Driver %s cannot run a new conversation here: %s"
              (or driver "picked") (or (alist-get 'error json)
                                       "Workbench gave no reason")))
     ((equal code "cid_reused")
      "Workbench took this for an earlier request and opened nothing: /new again")
     (t (emacs-os-commander--error-text status json t)))))

(defun emacs-os-commander--new-options ()
  "Return what Workbench's New chat offers, or signal a `user-error'.
It must be on; the answer names the projects and the drivers."
  (pcase-let ((`(,status . ,json)
               (emacs-os-commander--request-now "/api/v1/thread/new?profiles=1" t)))
    (unless (eql status 200)
      (user-error "%s" (emacs-os-commander--new-error status json)))
    (unless (alist-get 'on json)
      (user-error "%s" (emacs-os-commander--new-error
                        403 '((code . "new_chat_off")))))
    json))

(defun emacs-os-commander--new-driver (options)
  "Return the driver to start a conversation on, from OPTIONS.
OPTIONS is Workbench's New chat answer.  Signal a `user-error' when
the driver wanted cannot run here."
  (let* ((drivers (alist-get 'drivers options))
         (wanted emacs-os-commander-new-driver)
         (entry (and wanted
                     (seq-find (lambda (d) (equal (alist-get 'driver d) wanted))
                               drivers))))
    (cond
     ((and wanted (not entry))
      (user-error "Driver %s is not installed where Workbench runs" wanted))
     ((and entry (not (alist-get 'ok entry)))
      (user-error "Driver %s cannot run a new conversation here: %s"
                  wanted (alist-get 'why entry)))
     (wanted)
     ((alist-get 'driver options))
     (t (user-error "No driver can run a new conversation here%s"
                    (mapconcat (lambda (d)
                                 (format "; %s: %s" (alist-get 'driver d)
                                         (alist-get 'why d)))
                               drivers ""))))))

(defun emacs-os-commander--new-note (json)
  "Return the note that names the conversation JSON describes.
JSON is Workbench's answer to a new conversation."
  (let ((resume (alist-get 'resume json)))
    (concat (format "New conversation %s in %s: what you type goes there."
                    (alist-get 'thread json)
                    (abbreviate-file-name emacs-os-commander-directory))
            (if resume (format "\n  At your computer: %s" resume) ""))))

(defun emacs-os-commander--new-title (json text)
  "Return the title of the conversation JSON, Workbench's answer, names.
That is its row's in the answer's state `threads', else TEXT, its
first message, cut to a line."
  (let* ((id (alist-get 'thread json))
         (row (seq-find (lambda (r) (equal (alist-get 'thread r) id))
                        (alist-get 'threads (alist-get 'state json)))))
    (or (emacs-os-commander--nonblank (alist-get 'title row))
        (truncate-string-to-width
         (string-trim (replace-regexp-in-string "[ \t\n\r]+" " " text))
         40 nil nil "…"))))

(defun emacs-os-commander--new-started (buffer generation started status json
                                               driver text)
  "Show in BUFFER the answer STATUS and JSON to a new conversation.
DRIVER is the driver asked for and TEXT the first message.  On
success, later lines go to it, and its replies to the first message,
sent at STARTED, are awaited unless GENERATION was cancelled."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (and (eql status 200) (alist-get 'thread json)))
          (progn
            (emacs-os-commander--report-note
             (emacs-os-commander--new-error status json driver) t)
            (emacs-os-commander--finish buffer generation))
        (emacs-os-commander--set-thread
         (alist-get 'thread json)
         (emacs-os-commander--new-title json text))
        (when (and (> emacs-os-commander--pending 0)
                   (= generation emacs-os-commander--generation))
          (setq emacs-os-commander--pending-target
                (list (emacs-os-commander--target) t)))
        (emacs-os-commander--report-note (emacs-os-commander--new-note json) nil)
        (emacs-os-commander--wait buffer generation
                                  (alist-get 'id (alist-get 'message json))
                                  started nil t)))))

(defun emacs-os-commander--new (text)
  "Start a new conversation in this directory with TEXT as its first line.
With TEXT nil, read it.  Workbench runs the conversation itself; later
lines go to it.  Signal a `user-error' when it cannot start."
  (emacs-os-commander--check-owner "start a conversation")
  (let* ((driver (emacs-os-commander--new-driver
                  (emacs-os-commander--new-options)))
         (text (string-trim (or text (read-string "First message: "))))
         (buffer (current-buffer))
         (generation emacs-os-commander--generation)
         (started (current-time)))
    (when (string-empty-p text)
      (user-error "A new conversation starts with a message"))
    (emacs-os-commander--check-owner "start a conversation")
    (emacs-os-commander--set-pending 1)
    ;; The conversation has no id until Workbench answers.
    (setq emacs-os-commander--pending-target (list nil t))
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/thread/new"
         `((repo . ,(expand-file-name emacs-os-commander-directory))
           (driver . ,driver)
           (text . ,text)
           (cid . ,(emacs-os-commander--cid)))
         (lambda (status json)
           (emacs-os-commander--new-started buffer generation started
                                            status json driver text))
         t)
      (error
       (emacs-os-commander--report-note (error-message-string err) t)
       (emacs-os-commander--finish buffer generation)))))

;;;; Usage

;; How full the orchestrator's context is and how close its rate limits
;; are: `GET /api/v1/usage', and a `usage' event on the stream after
;; each turn, both {thread, context: {used, limit, percent} | null,
;; limits: [{kind, percent, resets_at | null}] | null}.  A limit's
;; `kind' is shown as the host names it ("five_hour", "seven_day", a
;; gateway's "spend_limit"); limits are null off a subscription and on
;; OpenCode.

(defun emacs-os-commander--usage-path ()
  "Return the chat path of the orchestrator's usage.
It names the picked conversation, else this directory."
  (concat "/api/v1/usage?" (emacs-os-commander--target-query)))

(defun emacs-os-commander--same-repo-p (repo)
  "Return t if REPO names `emacs-os-commander-directory'."
  (string= (directory-file-name (expand-file-name repo))
           (directory-file-name (expand-file-name emacs-os-commander-directory))))

(defun emacs-os-commander--set-usage (usage)
  "Record USAGE, the chat's usage object, and redraw the header line.
An object whose `repo' names another project is ignored, and so is one
of another conversation: the picked one's while one is picked, else
the directory's own, as Workbench last named it
\(`emacs-os-commander--home-thread')."
  (let ((repo (alist-get 'repo usage))
        (thread (alist-get 'thread usage))
        (want (or emacs-os-commander--thread emacs-os-commander--home-thread)))
    (unless (or (and (stringp repo) (not (emacs-os-commander--same-repo-p repo)))
                (and want (stringp thread) (not (equal thread want))))
      (setq emacs-os-commander--usage usage)
      (force-mode-line-update))))

(defun emacs-os-commander--usage-tokens (n)
  "Return the token count N in short: 950, 1.5k, 124k, 1M."
  (let ((short (lambda (value unit)
                 (concat (string-remove-suffix ".0" (format "%.1f" value)) unit))))
    (cond ((< n 1000) (format "%d" n))
          ((< n 10000) (funcall short (/ n 1000.0) "k"))
          ((< n 1000000) (format "%dk" (round n 1000)))
          (t (funcall short (/ n 1000000.0) "M")))))

(defun emacs-os-commander--context-percent (context)
  "Return the percent of the context window CONTEXT uses, or nil.
It is CONTEXT's `percent', or else `used' over `limit'."
  (let ((percent (alist-get 'percent context))
        (used (alist-get 'used context))
        (limit (alist-get 'limit context)))
    (cond ((numberp percent) (round percent))
          ((and (numberp used) (numberp limit) (> limit 0))
           (round (* 100.0 used) limit)))))

(defun emacs-os-commander--context-text (context)
  "Return a phrase about CONTEXT, the usage's context object or nil."
  (let ((percent (emacs-os-commander--context-percent context))
        (used (alist-get 'used context))
        (limit (alist-get 'limit context)))
    (cond ((and percent (numberp used) (numberp limit))
           (format "Context %d%% (%s of %s)" percent
                   (emacs-os-commander--usage-tokens used)
                   (emacs-os-commander--usage-tokens limit)))
          (percent (format "Context %d%%" percent))
          ((numberp used)
           (format "Context %s used" (emacs-os-commander--usage-tokens used)))
          (t "Context not reported"))))

(defun emacs-os-commander--parse-time (value)
  "Return VALUE, epoch seconds or an ISO 8601 string, as a time, or nil.
A number past 1e11 is taken as milliseconds; an ISO 8601 time without
a zone is local time."
  (cond ((numberp value) (if (> value 1e11) (/ value 1000.0) value))
        ((not (stringp value)) nil)
        ((string-match-p "\\`[0-9]+\\(?:\\.[0-9]+\\)?\\'" value)
         (emacs-os-commander--parse-time (string-to-number value)))
        (t (ignore-errors (parse-iso8601-time-string value)))))

(defun emacs-os-commander--format-reset (value)
  "Return VALUE, a limit's `resets_at', as a local time to show.
Today's is a time of day, this week's has the weekday, a later one
the date.  A VALUE that is not a time is shown as it is."
  (let ((time (emacs-os-commander--parse-time value))
        (now (current-time)))
    (if (not time)
        (format "%s" value)
      (format-time-string
       (cond ((equal (format-time-string "%F" time) (format-time-string "%F" now))
              "%H:%M")
             ((time-less-p time (time-add now (* 6 86400))) "%a %H:%M")
             (t "%b %-d %H:%M"))
       time))))

(defun emacs-os-commander--limit-text (limit)
  "Return a phrase about LIMIT, one of the usage's rate limits.
It is named by its `kind', as the host gives it."
  (let ((kind (or (alist-get 'kind limit) "limit"))
        (percent (alist-get 'percent limit))
        (resets (alist-get 'resets_at limit)))
    (concat (if (numberp percent)
                (format "%s %d%%" kind (round percent))
              (format "%s not reported" kind))
            (if resets
                (format " (resets %s)" (emacs-os-commander--format-reset resets))
              ""))))

(defun emacs-os-commander--usage-text (usage)
  "Return the line that shows USAGE, the chat's usage object."
  (string-join
   (cons (emacs-os-commander--context-text (alist-get 'context usage))
         (or (mapcar #'emacs-os-commander--limit-text (alist-get 'limits usage))
             '("limits not reported")))
   " · "))

(defun emacs-os-commander--usage-header ()
  "Return the header line's context part, or \"\" when it is not known."
  (let ((percent (emacs-os-commander--context-percent
                  (alist-get 'context emacs-os-commander--usage))))
    (if (not percent)
        ""
      (propertize (format "   ctx %d%%" percent)
                  'face (if (>= percent emacs-os-commander-usage-warning-percent)
                            'warning
                          'emacs-os-commander-dim)
                  'help-echo (emacs-os-commander--usage-text
                              emacs-os-commander--usage)))))

(defun emacs-os-commander--usage-error (status json &optional target)
  "Return a line describing a failed usage request with STATUS and JSON.
TARGET is the alist the request named, or nil for the one named now."
  (let ((as-user (emacs-os-commander--target-as-user-p target)))
    (if (emacs-os-commander--old-workbench-p status json as-user)
        "This Workbench cannot report usage yet"
      (emacs-os-commander--error-text status json as-user target))))

(defun emacs-os-commander--fetch-usage (callback)
  "Ask the chat for the orchestrator's usage, then call CALLBACK.
CALLBACK is called in the commander buffer with STATUS and JSON, after
a usage answered is recorded.  An answer about a conversation no
longer the one named, after /resume or /new, is not recorded.  A
request that cannot be sent (no token) signals its error."
  (let ((buffer (current-buffer))
        (target (emacs-os-commander--target)))
    (emacs-os-commander--request
     "GET" (emacs-os-commander--usage-path) nil
     (lambda (status json)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (when (and (eql status 200)
                      (equal target (emacs-os-commander--target)))
             ;; Asked by the directory: Workbench names its conversation.
             (when (assq 'repo target)
               (setq emacs-os-commander--home-thread
                     (and (stringp (alist-get 'thread json))
                          (alist-get 'thread json))))
             (emacs-os-commander--set-usage json))
           (funcall callback status json))))
     (emacs-os-commander--target-as-user-p target))))

(defun emacs-os-commander--usage-refresh ()
  "Bring the header line's usage up to date, quietly.
A Workbench without usage, or a failed request, changes nothing."
  (ignore-errors (emacs-os-commander--fetch-usage #'ignore)))

(defun emacs-os-commander--show-usage (report)
  "Ask the chat for the orchestrator's usage and show it with REPORT.
REPORT is called in the commander buffer with a line and non-nil when
it failed."
  ;; `emacs-os-commander--fetch-usage' names this target.
  (let ((target (emacs-os-commander--target)))
    (condition-case err
        (emacs-os-commander--fetch-usage
         (lambda (status json)
           (if (eql status 200)
               (funcall report (emacs-os-commander--usage-text json) nil)
             (funcall report
                      (emacs-os-commander--usage-error status json target) t))))
      (error (funcall report (error-message-string err) t)))))

;;;###autoload
(defun emacs-os-commander-usage ()
  "Show how full the orchestrator's context is and its rate limits.
The answer comes in the echo area; the header line of the commander
shows the context's share from then on, kept current after each turn."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--show-usage #'emacs-os-commander--report-message)))

;;;; What the orchestrator is doing

;; While a reply is pending the header shows what the orchestrator is
;; doing, after the spinner.  Three sources tell it:
;;
;; - the listener's `waiting' fact, {kind, tool, since, what?}, a dialog
;;   up in its terminal, in the stream's state and patch events and in
;;   each long poll's `listener' (only when the listener works in this
;;   directory: another project's dialog is not this conversation's).
;;   Workbench serves it to every token, but its docs/chat-api.md lists
;;   the listener as {session, cwd, pid, start, machine?, parent?, busy,
;;   driver} and names `waiting' only in the user's state `driver': it is
;;   asked to document it on the listener, for any client.  Without it
;;   the header falls back to the activity line or "thinking";
;; - the conversation's activity, {thread, state: idle | working |
;;   waiting, line, tool | null, what | null, since}: an `activity'
;;   event on the stream at each change, and `GET /api/v1/activity'
;;   (repo or thread), read once when a send is answered and once when
;;   the stream connects again, for a turn already running.  Idle ends
;;   the turn; waiting is a dialog, like the listener's fact.  The agent
;;   token reads its own conversation's; a conversation picked with
;;   /new or /resume is read with the delegate token, whose stream
;;   carries its events.  A Workbench without it sends none and
;;   answers the read 404, and the header falls back;
;; - `thread_state' on the send's and the long polls' answers, {state,
;;   since, tasks: [{name, phase}]}, for a conversation Workbench runs.
;;
;; A dialog beats the activity line, which beats the conversation's
;; state, as in Workbench's own state line (waiting beats working).

(defconst emacs-os-commander--waiting-words
  '(("permission" . "a permission for %s")
    ("question" . "a question")
    ("plan" . "a plan to approve")
    ("elicitation" . "a form from %s")
    ("consent" . "a yes for %s"))
  "What the orchestrator waits on, by the `kind' of its `waiting' fact.
A %s is replaced by the fact's `tool'.  The words are Workbench's.")

(defvar-local emacs-os-commander--activity nil
  "The last `activity' event of this reply's turn: an alist, or nil.")

(defvar-local emacs-os-commander--activity-thread nil
  "Id of the conversation the pending request went to, or nil.
Workbench's answer names it; it is not the conversation picked for
sending, `emacs-os-commander--thread'.")

(defvar-local emacs-os-commander--thread-state nil
  "The last `thread_state' the chat answered for that conversation, or nil.")

(defun emacs-os-commander--activity-clear ()
  "Forget what the orchestrator was doing: no reply is pending."
  (setq emacs-os-commander--activity nil
        emacs-os-commander--activity-thread nil
        emacs-os-commander--thread-state nil))

(defun emacs-os-commander--activity-ours-p (thread)
  "Return t if THREAD, an activity's conversation id or nil, is the reply's.
The reply's conversation is the one the send's answer named; before
that answer, the picked one or this directory's own."
  (let ((want (or emacs-os-commander--activity-thread
                  emacs-os-commander--thread
                  emacs-os-commander--home-thread)))
    (and (or (not (stringp thread))
             (null want)
             (equal thread want))
         t)))

(defun emacs-os-commander--activity-ended-p (json)
  "Return t if JSON, an activity, says the turn is over.
State idle says so, whatever its line; an activity without a state,
by its empty line."
  (let ((state (alist-get 'state json)))
    (and (if state
             (equal state "idle")
           (equal (alist-get 'line json) ""))
         t)))

(defun emacs-os-commander--activity-event (json)
  "Record JSON, an activity, while a reply is pending.
An activity of another conversation is ignored; state idle means the
turn ended.  A sandbox buffer records none: an activity's line and
what it works on are the sandboxed agent's words, and the header line
is read out by emacs-os-mcp's `state', which the private mark does
not cover."
  (when (and (> emacs-os-commander--pending 0)
             (not emacs-os-commander--sandbox)
             (emacs-os-commander--activity-ours-p (alist-get 'thread json)))
    (setq emacs-os-commander--activity
          (unless (emacs-os-commander--activity-ended-p json) json))
    (force-mode-line-update)))

(defun emacs-os-commander--activity-path (target)
  "Return the chat path of the activity of TARGET, a request's target."
  (pcase-let ((`((,key . ,value)) target))
    (format "/api/v1/activity?%s=%s" key (url-hexify-string value))))

(defun emacs-os-commander--activity-refresh ()
  "Read once what the pending reply's conversation is doing, quietly.
Only while a reply is pending: a change comes on the stream, but a
turn already running when the send landed, or when the stream
reconnected, sends none until its next step.  Any answer but 200, an
older Workbench's 404 or 403 included, changes nothing.  Never in a
sandbox buffer: see `emacs-os-commander--activity-event'."
  (when (and (> emacs-os-commander--pending 0)
             (not emacs-os-commander--sandbox))
    (pcase-let ((`(,target ,as-user)
                 (or emacs-os-commander--pending-target
                     (list (emacs-os-commander--target)
                           (emacs-os-commander--as-user-p)))))
      (when target
        (let ((buffer (current-buffer)))
          (ignore-errors
            (emacs-os-commander--request
             "GET" (emacs-os-commander--activity-path target) nil
             (lambda (status json)
               (when (and (eql status 200) (consp json) (buffer-live-p buffer))
                 (with-current-buffer buffer
                   (emacs-os-commander--activity-event json))))
             as-user)))))))

(defun emacs-os-commander--activity-note-answer (json)
  "Record the conversation and its state from JSON, a send's or a wait's.
A sandbox buffer keeps no state: its tasks' names are not shown."
  (when (> emacs-os-commander--pending 0)
    (let ((state (alist-get 'thread_state json)))
      (when (and (consp state) (not emacs-os-commander--sandbox))
        (setq emacs-os-commander--thread-state state))
      (when-let* ((thread (or (alist-get 'thread json)
                              (alist-get 'thread state))))
        (when (stringp thread)
          (setq emacs-os-commander--activity-thread thread))))
    (force-mode-line-update)))

(defun emacs-os-commander--listener-here-p ()
  "Return t if the listener works in `emacs-os-commander-directory'."
  (let ((cwd (alist-get 'cwd emacs-os-commander--listener)))
    (and (stringp cwd)
         (string-prefix-p
          (file-name-as-directory (expand-file-name emacs-os-commander-directory))
          (file-name-as-directory (expand-file-name cwd)))
         t)))

(defun emacs-os-commander--elapsed (since)
  "Return how long ago SINCE was: \"12s\", \"3m\".
SINCE is epoch seconds or milliseconds, or an ISO 8601 time; see
`emacs-os-commander--parse-time'.  Return nil when it is not a time
in the last day."
  (when-let* ((time (emacs-os-commander--parse-time since)))
    (let ((ago (float-time (time-since time))))
      (cond ((or (< ago 0) (>= ago 86400)) nil)
            ((< ago 60) (format "%ds" ago))
            ((< ago 3600) (format "%dm" (/ ago 60)))
            (t (format "%dh" (/ ago 3600)))))))

(defun emacs-os-commander--waiting-text (waiting)
  "Return a line for WAITING, a listener's `waiting' fact, or nil."
  (when-let* ((words (cdr (assoc (alist-get 'kind waiting)
                                 emacs-os-commander--waiting-words))))
    (let ((tool (string-remove-prefix
                 "mcp:" (format "%s" (or (alist-get 'tool waiting) "a tool"))))
          (what (alist-get 'what waiting)))
      (concat "waiting on you: "
              (if (string-search "%s" words) (format words tool) words)
              (if (and (stringp what) (not (string-empty-p what)))
                  (format " (%s)" (string-trim what))
                "")))))

(defun emacs-os-commander--thread-state-text (state)
  "Return a line for STATE, a conversation's `thread_state', or nil.
Nil when it only says the turn runs: the spinner says that already."
  (let ((running (seq-filter (lambda (task)
                               (member (alist-get 'phase task) '("running" "testing")))
                             (alist-get 'tasks state))))
    (pcase (alist-get 'state state)
      ("waiting" "waiting on you at the computer")
      ("terminal" "taken over at the computer")
      ("interrupted" "cut off by a restart")
      ("running"
       (when running
         (format "%d task%s running: %s" (length running)
                 (if (cdr running) "s" "")
                 (mapconcat (lambda (task) (format "%s" (alist-get 'name task)))
                            running ", ")))))))

(defun emacs-os-commander--nonblank (value)
  "Return VALUE when it is a string that is not blank, else nil."
  (and (stringp value) (not (string-blank-p value)) value))

(defun emacs-os-commander--activity-event-text (event)
  "Return a line for EVENT, an activity, or nil.
A working activity shows its line, or its tool and what it works on;
a waiting one is a dialog, \"waiting on you: ...\"."
  (let* ((line (emacs-os-commander--nonblank (alist-get 'line event)))
         (tool (emacs-os-commander--nonblank (alist-get 'tool event)))
         (what (emacs-os-commander--nonblank (alist-get 'what event)))
         (text (or line
                   (and tool (concat tool (if what (format " (%s)" what) "")))
                   what)))
    (cond ((equal (alist-get 'state event) "waiting")
           (concat "waiting on you" (if text (concat ": " text) "")))
          (text))))

(defun emacs-os-commander--activity-line ()
  "Return (LINE . SINCE): what the orchestrator is doing, or nil.
Always nil in a sandbox buffer, whose header says only \"thinking\"."
  (let ((waiting (and (emacs-os-commander--listener-here-p)
                      (alist-get 'waiting emacs-os-commander--listener)))
        (event emacs-os-commander--activity)
        (state emacs-os-commander--thread-state)
        line)
    (cond
     (emacs-os-commander--sandbox nil)
     ((and (consp waiting)
           (setq line (emacs-os-commander--waiting-text waiting)))
      (cons line (alist-get 'since waiting)))
     ;; A dialog the activity reports outranks any working line.
     ((and event (equal (alist-get 'state event) "waiting")
           (setq line (emacs-os-commander--activity-event-text event)))
      (cons line (alist-get 'since event)))
     ((and event
           (setq line (emacs-os-commander--activity-event-text event)))
      (cons line (alist-get 'since event)))
     ((and (consp state)
           (setq line (emacs-os-commander--thread-state-text state)))
      (cons line (alist-get 'since state))))))

(defun emacs-os-commander--activity-text (room)
  "Return what the orchestrator is doing, fit to ROOM columns, or nil.
Nil when there is nothing to show or too little room for it."
  (when-let* ((activity (emacs-os-commander--activity-line))
              ((>= room emacs-os-commander--activity-min-width)))
    (let* ((line (replace-regexp-in-string "[ \t\n\r]+" " "
                                           (string-trim (car activity))))
           (elapsed (emacs-os-commander--elapsed (cdr activity)))
           (tail (if elapsed (concat " · " elapsed) ""))
           (width (- room (string-width tail))))
      (when (< width emacs-os-commander--activity-min-width)
        (setq tail "" width room))
      (concat (truncate-string-to-width line width nil nil "…")
              (propertize tail 'face 'emacs-os-commander-dim)))))

;;;; Permission mode

;; The orchestrator's permission mode: Claude Code's default, plan,
;; acceptEdits, bypassPermissions, or the driver's own.  Anyone with
;; the agent token may read the mode and switch among the asking modes;
;; a mode that bypasses asking is the user's, so it goes with the
;; delegate token after a yes.  A picked conversation's mode goes with
;; the delegate token, as every request about it does.  Claude Code's
;; mode cannot be set from here (`settable' false): press Shift+Tab in
;; its terminal.

(defun emacs-os-commander--mode-path ()
  "Return the chat path of the orchestrator's permission mode.
It names the picked conversation, else this directory."
  (concat "/api/v1/mode?" (emacs-os-commander--target-query)))

(defconst emacs-os-commander--mode-not-settable
  "The permission mode can't be changed from here: press Shift+Tab in its terminal"
  "What to say when Workbench cannot set the driver's permission mode.
Workbench's own text, when it gives one, is shown instead.")

(defun emacs-os-commander--mode-error (status json &optional as-user target)
  "Return a line describing a failed mode request with STATUS and JSON.
AS-USER non-nil means the request went with the delegate token.
TARGET is the alist the request named, or nil for the one named now."
  (let ((code (alist-get 'code json)))
    (cond
     ((emacs-os-commander--old-workbench-p status json as-user)
      "This Workbench cannot set the permission mode yet")
     ((equal code "not_settable")
      (or (alist-get 'error json) emacs-os-commander--mode-not-settable))
     (t (emacs-os-commander--error-text status json as-user target)))))

(defun emacs-os-commander--set-mode-info (mode)
  "Record MODE, the orchestrator's permission mode or nil, and redraw."
  (setq emacs-os-commander--mode mode)
  (force-mode-line-update))

(defun emacs-os-commander--mode-label (&optional short)
  "Return the header's note of the permission mode, or \"\" for default.
Nothing is shown for the default mode or while the mode is unknown.
SHORT means the mode's name alone."
  (let ((mode emacs-os-commander--mode))
    (if (or (null mode) (equal mode "default"))
        ""
      (propertize (format (if short "  %s" "  mode: %s") mode)
                  'face (if (emacs-os-commander--bypass-mode-p mode)
                            'warning
                          'emacs-os-commander-dim)))))

(defconst emacs-os-commander--asking-modes
  '("default" "plan" "acceptEdits" "dontAsk" "build")
  "Permission modes known to keep asking before the orchestrator acts.
Claude Code's default, plan and acceptEdits (which approves edits,
nothing else) ask; dontAsk refuses what is not approved already.
OpenCode's build and plan are its agents, which follow its own
permission rules.  Any other mode, such as bypassPermissions or auto
\(where a classifier approves), may approve without asking.")

(defun emacs-os-commander--bypass-mode-p (mode)
  "Return t if MODE may let the orchestrator act without asking you.
That is any mode not in `emacs-os-commander--asking-modes': one this
package does not know is treated as the riskier kind."
  (and (stringp mode)
       (not (member mode emacs-os-commander--asking-modes))
       t))

(defun emacs-os-commander--mode-choices ()
  "Return the chat's answer about the permission mode and its choices.
Record the current mode on the way.  It goes with the agent token, or
with the delegate token while a conversation is picked.  Signal a
`user-error' when the chat cannot give it."
  (pcase-let* ((as-user (emacs-os-commander--as-user-p))
               (`(,status . ,json)
                (emacs-os-commander--request-now
                 (emacs-os-commander--mode-path) as-user)))
    (unless (eql status 200)
      (user-error "%s" (emacs-os-commander--mode-error status json as-user)))
    (emacs-os-commander--set-mode-info (alist-get 'mode json))
    json))

(defun emacs-os-commander--pick-mode (choices)
  "Read a permission mode from CHOICES; nil if it is unchanged.
CHOICES is the chat's answer: `mode', the current one, and `modes',
the driver's list, or nil when the driver has none."
  (let ((current (alist-get 'mode choices))
        (modes (alist-get 'modes choices)))
    (unless modes
      ;; "%s", or the apostrophe turns curly.
      (user-error "%s" "The orchestrator's driver has no permission modes"))
    (let ((value (completing-read (format-prompt "Permission mode" current)
                                  modes nil t nil nil current)))
      (unless (or (string-empty-p value) (equal value current))
        value))))

(defun emacs-os-commander--confirm-mode (mode)
  "Return non-nil if MODE may be set: asked first when it bypasses asking."
  (or (not (emacs-os-commander--bypass-mode-p mode))
      (yes-or-no-p
       (format "Mode %s may let the orchestrator act without asking you first.  Set it? "
               mode))))

(defun emacs-os-commander--mode-set (buffer status json report as-user
                                            &optional target)
  "Show in BUFFER the answer STATUS and JSON to a mode change.
REPORT is called with the line to show and non-nil when it failed.
AS-USER non-nil means the change went with the delegate token.  TARGET
is the alist the change named, or nil for the one named now."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (eql status 200))
          (funcall report
                   (emacs-os-commander--mode-error status json as-user target) t)
        (let ((mode (alist-get 'mode json)))
          (emacs-os-commander--set-mode-info mode)
          (funcall report
                   (format "Permission mode: %s%s" mode
                           (pcase (alist-get 'applies json)
                             ("now" ", now")
                             ("next_turn" ", from the next turn")
                             (_ "")))
                   nil))))))

(defun emacs-os-commander--post-mode (mode report as-user)
  "Ask the chat to set the orchestrator's permission MODE, then REPORT.
REPORT is called in the commander buffer with a line and non-nil when
it failed.  AS-USER non-nil sends the delegate token."
  (let ((buffer (current-buffer))
        (target (emacs-os-commander--target)))
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/mode"
         `(,@target (mode . ,mode))
         (lambda (status json)
           (emacs-os-commander--mode-set buffer status json report as-user
                                         target))
         as-user)
      (error (funcall report (error-message-string err) t)))))

(defun emacs-os-commander--change-mode (mode report)
  "Set the permission MODE, or pick it when MODE is nil; then REPORT.
The choices are read first: when Workbench cannot set the driver's
mode (`settable' false), nothing is asked or sent and REPORT says how
to change it; an answer without `settable' is taken as settable, and a
refusal then comes from the POST.  The asking modes go with the agent
token (the delegate token while a conversation is picked); a mode that
bypasses asking needs the delegate token, and is confirmed first."
  (emacs-os-commander--check-owner "set the permission mode")
  (let* ((choices (emacs-os-commander--mode-choices))
         (current (alist-get 'mode choices)))
    (if (and (assq 'settable choices) (not (alist-get 'settable choices)))
        (funcall report
                 (format "Permission mode: %s.  %s" (or current "unknown")
                         emacs-os-commander--mode-not-settable)
                 nil)
      (let* ((mode (or mode (emacs-os-commander--pick-mode choices)))
             (bypass (emacs-os-commander--bypass-mode-p mode))
             (as-user (or bypass (emacs-os-commander--as-user-p))))
        ;; Before the yes: say how to make the token, not ask in vain.
        (when bypass
          (emacs-os-commander--token t))
        (if (and mode (emacs-os-commander--confirm-mode mode))
            (progn
              ;; The prompts could have been answered by emacs-os-mcp.
              (emacs-os-commander--check-owner "set the permission mode")
              (emacs-os-commander--post-mode mode report as-user))
          (funcall report "Permission mode unchanged" nil))))))

(defun emacs-os-commander--refresh-mode ()
  "Learn the orchestrator's permission mode for the header, quietly.
It asks with the agent token, or with the delegate token for a picked
conversation; a failure leaves the mode unknown."
  (let ((buffer (current-buffer))
        (target (emacs-os-commander--target)))
    (unless emacs-os-commander--sandbox
     (ignore-errors
      (emacs-os-commander--request
       "GET" (emacs-os-commander--mode-path) nil
       (lambda (status json)
         (when (and (eql status 200) (buffer-live-p buffer))
           (with-current-buffer buffer
             ;; Not about the conversation named since /resume or /new.
             (when (equal target (emacs-os-commander--target))
               (emacs-os-commander--set-mode-info (alist-get 'mode json))))))
       (emacs-os-commander--as-user-p))))))

;;;###autoload
(defun emacs-os-commander-set-mode (&optional mode)
  "Set the orchestrator's permission MODE, such as plan or acceptEdits.
Interactively, pick it with completion from the driver's modes.  A
mode that may let the orchestrator act without asking
\(bypassPermissions, auto, any not in `emacs-os-commander--asking-modes')
is confirmed first and needs the delegate token, see
`emacs-os-commander-user-token-login'.  When Workbench cannot set the
driver's mode (Claude Code's), it says to press Shift+Tab in its
terminal.  Refused while an emacs-os-mcp tool call drives Emacs: only
you set it."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--change-mode mode
                                     #'emacs-os-commander--report-message)))

;;;; Conversations

;; A directory may hold several orchestrator conversations (Workbench
;; 2.6.3 and later).  The agent token's sends go to the most recently
;; active one; it may name another (`thread') only when its own request
;; opened it or the user lent it, so /resume lists them and sends to the
;; one picked with the delegate token, as the user.

(defun emacs-os-commander--thread-label (&optional id)
  "Return the title of the conversation ID, or ID without one.
ID defaults to the picked conversation; only its title is known."
  (let ((id (or id emacs-os-commander--thread)))
    (or (and (equal (car emacs-os-commander--thread-title) id)
             (cdr emacs-os-commander--thread-title))
        id)))

(defun emacs-os-commander--set-thread (id &optional title)
  "Send from now on to the conversation ID, titled TITLE.
ID nil goes back to this directory's own conversation."
  (setq emacs-os-commander--thread id
        emacs-os-commander--thread-title (and id title (cons id title))
        ;; The context and the mode are the conversation's: ask again.
        emacs-os-commander--usage nil
        emacs-os-commander--mode nil)
  (emacs-os-commander--usage-refresh)
  (emacs-os-commander--refresh-mode)
  (force-mode-line-update))

(defun emacs-os-commander--here-p (thread)
  "Return t if THREAD, a row of the state's `threads', is this directory's."
  (let ((repo (alist-get 'repo thread)))
    (and (stringp repo)
         (not (string-empty-p repo))
         (string-prefix-p (file-name-as-directory (expand-file-name repo))
                          (file-name-as-directory
                           (expand-file-name emacs-os-commander-directory)))
         t)))

(defun emacs-os-commander--row-thread (row)
  "Return the conversation ROW, a chat message, belongs to, or nil.
A driver's row names it; a message to the driver may name it only in
its receipt."
  (or (alist-get 'thread row)
      (alist-get 'thread (alist-get 'received row))))

(defun emacs-os-commander--last-rows (rows)
  "Return a hash table of each conversation's newest row among ROWS."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (row rows)
      (let ((id (emacs-os-commander--row-thread row)))
        (when (stringp id)
          (puthash id row table))))
    table))

(defun emacs-os-commander--ago (ts)
  "Return how long ago TS, in seconds since the epoch, was."
  (let ((secs (max 0 (floor (- (float-time) ts)))))
    (cond ((< secs 60) "just now")
          ((< secs 3600) (format "%dm ago" (/ secs 60)))
          ((< secs 86400) (format "%dh ago" (/ secs 3600)))
          (t (format "%dd ago" (/ secs 86400))))))

(defun emacs-os-commander--conversations ()
  "Return (THREADS . ROWS): this directory's conversations, recent rows.
Both come from the chat's state, read with the delegate token: an agent
token's view has no `threads', and Workbench lists them only while two
or more conversations can take a message, or one runs headless.
Signal a `user-error' when there is nothing to pick from."
  (pcase-let ((`(,status . ,json)
               (emacs-os-commander--request-now "/api/v1/state?profiles=1" t)))
    (unless (eql status 200)
      (user-error "%s" (emacs-os-commander--error-text status json t)))
    (let ((all (alist-get 'threads json))
          (sandboxed nil))
      (unless all
        (user-error "Workbench lists no other conversation to switch to: it lists them while two or more can take a message, or one runs headless"))
      (let ((here (seq-filter #'emacs-os-commander--here-p all)))
        (unless here
          (user-error "No conversation in %s to switch to"
                      (abbreviate-file-name emacs-os-commander-directory)))
        ;; The rows of a sandboxed conversation give /resume only their
        ;; time, which tells its threads apart (they share one fixed
        ;; title): its words are untrusted and stay in its own buffer.
        (setq sandboxed (mapcar (lambda (thread) (alist-get 'thread thread))
                                (seq-filter (lambda (thread)
                                              (alist-get 'profile thread))
                                            all)))
        (cons here
              (mapcar (lambda (row)
                        (let ((thread (emacs-os-commander--row-thread row)))
                          (if (member thread sandboxed)
                              `((thread . ,thread) (ts . ,(alist-get 'ts row)))
                            row)))
                      (alist-get 'messages json)))))))

(defun emacs-os-commander--thread-candidates (threads)
  "Return an alist (LABEL . THREAD) of THREADS, each label unique.
A label is the conversation's title; a title used twice gets its id."
  (let ((titles (mapcar (lambda (thread)
                          (or (alist-get 'title thread) (alist-get 'thread thread)))
                        threads)))
    (cl-mapcar (lambda (title thread)
                 (cons (if (> (cl-count title titles :test #'equal) 1)
                           (format "%s (%s)" title (alist-get 'thread thread))
                         title)
                       thread))
               titles threads)))

(defun emacs-os-commander--thread-annotation (thread row current)
  "Return the completion annotation of THREAD, whose newest row is ROW.
CURRENT is the id of the conversation picked before, or nil."
  (if (alist-get 'profile thread)
      (propertize (concat "  sandbox "
                          (format "%s" (alist-get 'profile thread))
                          (and (numberp (alist-get 'ts row))
                               (concat " · " (emacs-os-commander--ago
                                              (alist-get 'ts row)))))
                  'face 'completions-annotations)
  (let* ((text (and row (alist-get 'text row)))
         (line (and (stringp text)
                    (truncate-string-to-width
                     (string-trim (replace-regexp-in-string "[ \t\n]+" " " text))
                     50 nil nil "…")))
         (parts (delq nil
                      (list (if (alist-get 'live thread)
                                (alist-get 'status thread)
                              "gone")
                            (alist-get 'driver thread)
                            (and (alist-get 'listens thread) "listening")
                            (and current
                                 (equal (alist-get 'thread thread) current)
                                 "picked")
                            (and (numberp (alist-get 'ts row))
                                 (emacs-os-commander--ago (alist-get 'ts row)))
                            (and line (not (string-empty-p line)) line)))))
    (propertize (concat "  " (string-join parts " · "))
                'face 'completions-annotations))))

(defun emacs-os-commander--read-thread (threads rows)
  "Read one of THREADS with completion; return it, or `current'.
ROWS, the chat's recent messages, give each its last words and time.
`current' means this directory's own conversation."
  (let* ((candidates (emacs-os-commander--thread-candidates threads))
         (last (emacs-os-commander--last-rows rows))
         ;; The annotations run in the minibuffer, away from this
         ;; buffer's local value.
         (current emacs-os-commander--thread)
         (picked (car (cl-rassoc-if (lambda (thread)
                                      (equal (alist-get 'thread thread) current))
                                    candidates)))
         (default (or picked "current"))
         (annotate
          (lambda (label)
            (let ((thread (cdr (assoc label candidates))))
              (if thread
                  (emacs-os-commander--thread-annotation
                   thread (gethash (alist-get 'thread thread) last) current)
                (propertize "  this directory's own conversation, the agent token's"
                            'face 'completions-annotations)))))
         (table (lambda (string pred action)
                  (if (eq action 'metadata)
                      `(metadata (category . emacs-os-commander-thread)
                                 (annotation-function . ,annotate)
                                 (display-sort-function . identity))
                    (complete-with-action action
                                          (cons "current" (mapcar #'car candidates))
                                          string pred))))
         (choice (completing-read (format-prompt "Conversation" default)
                                  table nil t nil nil default)))
    (if (equal choice "current")
        'current
      (cdr (assoc choice candidates)))))

(defun emacs-os-commander--find-thread (arg threads)
  "Return the one of THREADS whose id or title is ARG.
Signal a `user-error' when none is."
  (or (seq-find (lambda (thread)
                  (or (equal arg (alist-get 'thread thread))
                      (equal arg (alist-get 'title thread))))
                threads)
      (user-error "No conversation %s here: /resume alone lists them" arg)))

(defun emacs-os-commander--gone-thread-p (status json)
  "Return t if STATUS and JSON say the conversation asked about is gone.
Workbench answers both an unknown route and an unknown conversation
with 404 not_found; only the second says \"no conversation\"."
  (and (emacs-os-commander--old-workbench-p status json t)
       (string-prefix-p "no conversation" (or (alist-get 'error json) ""))
       t))

(defun emacs-os-commander--switch-thread (thread)
  "Send from now on to THREAD, a row of the state's `threads'.
Return the line that says so, with the conversation's state when this
Workbench gives it."
  (let ((id (alist-get 'thread thread))
        (title (or (alist-get 'title thread) (alist-get 'thread thread))))
    (pcase-let ((`(,status . ,json)
                 (emacs-os-commander--request-now
                  (concat "/api/v1/thread/state?profiles=1&thread="
                          (url-hexify-string id))
                  t)))
      (cond
       ((or (emacs-os-commander--gone-thread-p status json)
            (equal (alist-get 'code json) "no_thread"))
        (user-error "Conversation %s is gone" title))
       ((not (or (eql status 200)
                 (emacs-os-commander--old-workbench-p status json t)))
        (user-error "%s" (emacs-os-commander--error-text status json t))))
      (if (or (alist-get 'profile json) (alist-get 'profile thread))
          ;; A sandboxed conversation never takes this buffer: it has
          ;; a buffer of its own, marked private.
          (emacs-os-commander--sandbox-attach
           id (or (alist-get 'profile json) (alist-get 'profile thread))
           status json)
        (emacs-os-commander--set-thread id title)
        (concat (format "Now in %s%s: lines go there as you, with the delegate token"
                        title
                        (if (alist-get 'state json)
                            (format " (%s)" (alist-get 'state json))
                          ""))
                (cond ((eql status 200)
                       (if (alist-get 'attach json)
                           (format ".  At your computer: %s" (alist-get 'attach json))
                         ""))
                      (t ".  This Workbench cannot show a conversation's state yet")))))))

(defun emacs-os-commander--resume (arg report)
  "Switch to the conversation ARG, an id or title, or pick one if nil.
ARG \"current\" goes back to this directory's own conversation.
REPORT is called with the line to show and non-nil when it failed.
Refused while emacs-os-mcp drives Emacs: lines to the conversation
picked speak as you."
  (when emacs-os-commander--sandbox
    ;; A sandbox buffer stays on its conversation; the way out is the
    ;; commander's own buffer.
    (if (equal arg "current")
        (progn (save-current-buffer
                 (pop-to-buffer (emacs-os-commander-buffer)))
               (funcall report "Back in the commander's own buffer" nil))
      (user-error "This buffer is sandbox %s: /resume current goes back to the commander, /resume there picks another"
                  emacs-os-commander--sandbox)))
  (unless emacs-os-commander--sandbox
  (emacs-os-commander--check-owner "switch conversations")
  (let ((pick (if (equal arg "current")
                  'current
                (pcase-let ((`(,threads . ,rows)
                             (emacs-os-commander--conversations)))
                  (if arg
                      (emacs-os-commander--find-thread arg threads)
                    (emacs-os-commander--read-thread threads rows))))))
    (emacs-os-commander--check-owner "switch conversations")
    (cond
     ((and (eq pick 'current) (not emacs-os-commander--thread))
      (funcall report "Already in this directory's own conversation" nil))
     ((eq pick 'current)
      (emacs-os-commander--set-thread nil)
      (funcall report "Back in this directory's own conversation, with the agent token" nil))
     ((equal (alist-get 'thread pick) emacs-os-commander--thread)
      (funcall report (format "Still in %s" (emacs-os-commander--thread-label)) nil))
     (t (funcall report (emacs-os-commander--switch-thread pick) nil))))))

;;;###autoload
(defun emacs-os-commander-resume (&optional thread)
  "Switch the commander to another of its directory's conversations.
THREAD is a conversation's id or title, or \"current\" for the
directory's own; interactively, pick one with completion.  Workbench
lets an agent token name only a conversation it opened or was lent, so
lines to the one picked go with the delegate token, as yours."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--resume thread #'emacs-os-commander--report-message)))

;;;; Sandboxed conversations

;; /sandbox PROFILE starts a conversation with an agent that Workbench
;; runs in a sandbox, with one sandboxed Emacs as its only tool (mail:
;; no network, drafts only; browse: network, nothing of yours).  Its
;; replies are untrusted text, so each profile has a buffer of its own:
;; `*emacs-os commander: mail*', marked `emacs-os-mcp-private' from the
;; moment it exists so emacs-os-mcp's server will not read it out to the
;; orchestrator by accident (a soft guard, not a boundary: eval reaches
;; every buffer).  Nothing from such a buffer goes anywhere else: no
;; transcript, no /save, no echo area, no notification text, no history
;; file, no sender of a region or file.  What it is, is read from the
;; `profile' field Workbench reports for the conversation, never from
;; what was typed.

(defconst emacs-os-commander--sandbox-refused
  '(emacs-os-commander--cmd-new emacs-os-commander--cmd-mode
    emacs-os-commander--cmd-answer emacs-os-commander--cmd-away
    emacs-os-commander--cmd-back emacs-os-commander--cmd-start
    emacs-os-commander--cmd-status emacs-os-commander--cmd-save)
  "Command functions that belong to the commander's own buffer.
A sandboxed conversation has no permission prompts, no mode and no
orchestrator to start, and its text is never saved or copied.")

(defconst emacs-os-commander--sandbox-needs-thread
  '(emacs-os-commander--cmd-model emacs-os-commander--cmd-effort
    emacs-os-commander--cmd-usage emacs-os-commander--cmd-compact)
  "Command functions that act on the conversation a buffer names.
In a sandbox buffer that has none yet they would name this directory's
own, the orchestrator's: refused there, like a line typed.")

(defun emacs-os-commander--sandbox-unbound-p ()
  "Return t in a sandbox buffer with no sandboxed conversation in it.
It has none until Workbench confirms one, or after a start failed.
Every request without a conversation names the orchestrator's, so in
such a buffer nothing but /sandbox, /resume and the like may run."
  (and emacs-os-commander--sandbox
       (not emacs-os-commander--thread)
       t))

(defun emacs-os-commander--sandbox-unbound-note ()
  "Say that this sandbox buffer has no conversation to send to yet."
  (emacs-os-commander--note
   (format (if (> emacs-os-commander--pending 0)
               "  Sandbox %s is still starting: type again once it has"
             "  No sandboxed conversation here yet: /sandbox %s TEXT starts one")
           emacs-os-commander--sandbox)
   'emacs-os-commander-error))

(defvar emacs-os-commander--profile-descriptions nil
  "Alist (PROFILE . SENTENCE): what Workbench last said each profile is.
Plain words written by whoever wrote the profile file; absent when
Workbench gives none.")

(defun emacs-os-commander--remember-profiles (profiles)
  "Keep the descriptions of PROFILES, Workbench's list of {profile, ...}."
  (setq emacs-os-commander--profile-descriptions
        (delq nil
              (mapcar (lambda (entry)
                        (let ((text (alist-get 'description entry)))
                          (and (stringp text) (not (string-empty-p text))
                               (cons (alist-get 'profile entry)
                                     (emacs-os-commander--visible-chars text)))))
                      profiles))))

(defun emacs-os-commander--profile-description (profile)
  "Return the description of PROFILE as Workbench last gave it, or nil."
  (cdr (assoc profile emacs-os-commander--profile-descriptions)))

(defun emacs-os-commander--sandbox-buffer-name (profile)
  "Return the name of the buffer of the sandbox PROFILE."
  (format "*emacs-os commander: %s*" profile))

(defun emacs-os-commander--sandbox-honoured-p ()
  "Return t if this Emacs's server honours the private mark."
  (default-boundp 'emacs-os-mcp-private))

(defun emacs-os-commander--sandbox-insert-banner (profile)
  "Insert the banner of the sandbox PROFILE's buffer at point."
  (insert
   "\n"
   (propertize (format "   sandbox: %s\n" profile)
               'font-lock-face 'emacs-os-commander-sandbox)
   (propertize
    "   A sandboxed agent in a sandboxed Emacs, apart from your own.\n\n"
    'font-lock-face 'emacs-os-commander-dim)))

(defun emacs-os-commander--sandbox-setup (buffer profile)
  "Make BUFFER the buffer of the sandbox PROFILE: marked, plain, its own."
  (with-current-buffer buffer
    ;; No history file, and the mode reads none.
    (let ((emacs-os-commander-history-file nil))
      (emacs-os-commander-mode))
    ;; The mark first: no text is in the buffer yet.
    (setq-local emacs-os-mcp-private t
                emacs-os-commander--sandbox profile
                comint-input-ring-file-name nil
                ;; Scrolling only: no colour from the agent's escape
                ;; sequences, no password prompt on its words.
                comint-preoutput-filter-functions nil
                comint-output-filter-functions
                '(comint-postoutput-scroll-to-bottom)
                comint-inhibit-carriage-motion t)
    ;; No live links in the agent's words: a click would open its URL
    ;; in your own Emacs, outside any sandbox.  A global mode turned it
    ;; on with the major mode; it stays off, as the mode never changes.
    (when (bound-and-true-p goto-address-mode)
      (goto-address-mode -1))
    (let ((proc (make-pipe-process :name "emacs-os-commander-sandbox"
                                   :buffer buffer :noquery t)))
      (emacs-os-commander--sandbox-insert-banner profile)
      (set-marker (process-mark proc) (point))
      (emacs-os-commander--emit ""))
    (emacs-os-commander--unseen-install)))

(defun emacs-os-commander--sandbox-buffer (profile)
  "Return the buffer of the sandbox PROFILE, making it if needed."
  (let ((buffer (get-buffer-create
                 (emacs-os-commander--sandbox-buffer-name profile))))
    (unless (comint-check-proc buffer)
      (emacs-os-commander--sandbox-setup buffer profile))
    buffer))

(defun emacs-os-commander--sandbox-announce (profile)
  "Print the lines that say what the sandbox PROFILE's buffer is."
  (emacs-os-commander--note (format "  Now in sandbox %s." profile)
                            'emacs-os-commander-sandbox)
  (unless (emacs-os-commander--sandbox-honoured-p)
    (emacs-os-commander--note
     "  This Emacs does not honour the private mark: an agent that reads Emacs through emacs-os-mcp can read this buffer."
     'emacs-os-commander-error)))

(defun emacs-os-commander--sandbox-unconfirmed (profile status json)
  "Return why Workbench's STATUS and JSON do not confirm the sandbox PROFILE.
Nil means they do: the conversation's `profile' is PROFILE."
  (cond
   ((not (eql status 200))
    (format "Workbench did not confirm sandbox %s (%s): not reading that conversation"
            profile (emacs-os-commander--error-text status json t)))
   ((not (equal (alist-get 'profile json) profile))
    (format "Workbench does not say this conversation is sandbox %s: not reading it"
            profile))))

(defun emacs-os-commander--sandbox-state (id)
  "Return (STATUS . JSON), Workbench's state of the conversation ID."
  (emacs-os-commander--request-now
   (concat "/api/v1/thread/state?profiles=1&thread=" (url-hexify-string id))
   t))

(defun emacs-os-commander--sandbox-attach (id profile status json)
  "Show the conversation ID of the sandbox PROFILE in its own buffer.
STATUS and JSON are Workbench's answer about it.  Return the line that
says so.  The commander's own buffer is left as it is."
  (let ((why (emacs-os-commander--sandbox-unconfirmed profile status json)))
    (when why (user-error "%s" why)))
  (let ((buffer (emacs-os-commander--sandbox-buffer profile)))
    (with-current-buffer buffer
      (unless (equal emacs-os-commander--thread id)
        (emacs-os-commander--stop-waiting)
        (emacs-os-commander--set-thread
         id (format "sandbox: %s" profile))
        (emacs-os-commander--sandbox-announce profile)))
    ;; `pop-to-buffer' leaves the current buffer changed: a command
    ;; that goes on after it must find the buffer it started in.
    (save-current-buffer (pop-to-buffer buffer))
    (format "Now in sandbox %s, in its own buffer" profile)))

(defun emacs-os-commander--sandbox-started (buffer generation started
                                                   status json profile)
  "Go on in BUFFER with the answer STATUS and JSON to a new sandboxed start.
PROFILE is what was asked for, STARTED when, GENERATION as for waits."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let* ((id (alist-get 'thread json))
             (state (and (eql status 200) id
                         (emacs-os-commander--sandbox-state id)))
             (why (and state
                       (emacs-os-commander--sandbox-unconfirmed
                        profile (car state) (cdr state)))))
        (cond
         ((not (and (eql status 200) id))
          (emacs-os-commander--report-note
           (emacs-os-commander--new-error status json "opencode") t)
          (emacs-os-commander--finish buffer generation))
         (why
          ;; Workbench made a conversation it does not call sandboxed:
          ;; never read it here.
          (emacs-os-commander--report-note why t)
          (emacs-os-commander--finish buffer generation))
         (t
          (emacs-os-commander--set-thread id (format "sandbox: %s" profile))
          (when (and (> emacs-os-commander--pending 0)
                     (= generation emacs-os-commander--generation))
            (setq emacs-os-commander--pending-target
                  (list (emacs-os-commander--target) t)))
          (emacs-os-commander--sandbox-announce profile)
          (emacs-os-commander--wait buffer generation
                                    (alist-get 'id (alist-get 'message json))
                                    started nil t)))))))

(defun emacs-os-commander--sandbox-choose (arg profiles)
  "Return (PROFILE . TEXT) from ARG, a profile and a message, or ask.
PROFILES is Workbench's list of {profile, ok, why}.  Signal a
`user-error' for a profile that is unknown or cannot run."
  (let* ((names (mapcar (lambda (entry) (alist-get 'profile entry)) profiles))
         (arg (and arg (string-trim arg)))
         (arg (and arg (not (string-empty-p arg)) arg))
         (space (and arg (string-match "[ \t\n]" arg)))
         (name (cond (space (substring arg 0 space))
                     (arg)
                     (names
                      (completing-read
                       "Sandbox profile: "
                       (lambda (string pred action)
                         (if (eq action 'metadata)
                             `(metadata
                               (annotation-function
                                . ,(lambda (candidate)
                                     (let ((entry (seq-find
                                                   (lambda (e)
                                                     (equal (alist-get 'profile e)
                                                            candidate))
                                                   profiles)))
                                       (if (alist-get 'ok entry)
                                           (concat "  ready"
                                                   (let ((d (emacs-os-commander--profile-description
                                                             candidate)))
                                                     (and d (concat " · " d))))
                                         (format "  cannot run: %s"
                                                 (alist-get 'why entry)))))))
                           (complete-with-action action names string pred)))
                       nil t))
                     (t (user-error "Workbench has no sandbox profile yet"))))
         (entry (seq-find (lambda (e) (equal (alist-get 'profile e) name))
                          profiles))
         (text (and space (string-trim (substring arg space)))))
    (unless entry
      (user-error "No sandbox profile %s: %s" name
                  (if names (string-join names ", ") "Workbench lists none")))
    (unless (alist-get 'ok entry)
      (user-error "Sandbox %s cannot run here: %s" name
                  (or (alist-get 'why entry) "Workbench gave no reason")))
    (cons name (and text (not (string-empty-p text)) text))))

(defun emacs-os-commander--sandbox-start (arg)
  "Start a sandboxed conversation: ARG is a profile and its first message.
Either may be missing and is then asked for.  Return a line about it.
Signal a `user-error' when it cannot start."
  (emacs-os-commander--check-owner "start a sandboxed conversation")
  (let* ((options (emacs-os-commander--new-options))
         (profiles (if (assq 'profiles options)
                       (alist-get 'profiles options)
                     (user-error "This Workbench cannot run sandboxed conversations yet")))
         (_ (emacs-os-commander--remember-profiles profiles))
         (choice (emacs-os-commander--sandbox-choose arg profiles))
         (profile (car choice))
         (text (string-trim
                (or (cdr choice)
                    (read-string (format "First message to sandbox %s: "
                                         profile)))))
         (buffer (emacs-os-commander--sandbox-buffer profile)))
    (when (string-empty-p text)
      (user-error "A sandboxed conversation starts with a message"))
    (emacs-os-commander--check-owner "start a sandboxed conversation")
    (with-current-buffer buffer
      (emacs-os-commander--stop-waiting)
      (let ((generation emacs-os-commander--generation)
            (started (current-time)))
        (emacs-os-commander--set-pending 1)
        (setq emacs-os-commander--pending-target (list nil t))
        (emacs-os-commander--emit
         (propertize (concat "▶ " text "\n") 'font-lock-face
                     'emacs-os-commander-dim))
        (condition-case err
            (emacs-os-commander--request
             "POST" "/api/v1/thread/new"
             `((repo . ,(expand-file-name emacs-os-commander-directory))
               (driver . "opencode")
               (profile . ,profile)
               (text . ,text)
               (cid . ,(emacs-os-commander--cid)))
             (lambda (status json)
               (emacs-os-commander--sandbox-started
                buffer generation started status json profile))
             t)
          (error
           (emacs-os-commander--report-note (error-message-string err) t)
           (emacs-os-commander--finish buffer generation)))))
    (save-current-buffer (pop-to-buffer buffer))
    (format "Starting sandbox %s, in its own buffer" profile)))

(defun emacs-os-commander--who-text ()
  "Return a few plain lines on which door this buffer is, and what it reaches."
  (if emacs-os-commander--sandbox
      (let ((d (emacs-os-commander--profile-description
                emacs-os-commander--sandbox)))
        (format "You are in sandbox %s%s.  It is an agent in a sandboxed Emacs, apart from your own; its replies are untrusted text.  /resume current goes back to the orchestrator."
                emacs-os-commander--sandbox
                (if d (concat ": " (string-remove-suffix "." d)) "")))
    (let ((open (delq nil
                      (mapcar (lambda (buffer)
                                (buffer-local-value 'emacs-os-commander--sandbox
                                                    buffer))
                              (buffer-list)))))
      (format "You are talking to the orchestrator%s: full power, with your own unlocked Emacs, for local work.  %s"
              (if emacs-os-commander--thread
                  (format " (conversation %s)" (emacs-os-commander--thread-label))
                "")
              (if open
                  (format "Sandboxes open: %s.  /sandbox PROFILE opens or starts one."
                          (string-join (sort open #'string<) ", "))
                "For risky work (mail, the web) /sandbox PROFILE starts a sandboxed agent.")))))

(defun emacs-os-commander--cmd-who (&optional _arg)
  "Say which door this buffer is: the orchestrator, or a sandbox."
  (emacs-os-commander--note (concat "  " (emacs-os-commander--who-text))))

;;;###autoload
(defun emacs-os-commander-who ()
  "Say in the echo area which door the current commander buffer is."
  (interactive)
  (with-current-buffer (emacs-os-commander--this-buffer)
    (message "%s" (emacs-os-commander--who-text))))

;;;###autoload
(defun emacs-os-commander-sandbox (&optional arg)
  "Start a sandboxed conversation with ARG, a profile and its first message.
Interactively, pick the profile and read the message.  The conversation
has a buffer of its own, `*emacs-os commander: PROFILE*'."
  (interactive)
  (with-current-buffer (if emacs-os-commander--sandbox
                           (current-buffer)
                         (emacs-os-commander-buffer))
    (emacs-os-commander--cmd-sandbox arg)))

;;;###autoload
(defun emacs-os-commander-verify-lines ()
  "Check the commander's setup for sandboxed conversations; return the lines.
Each is \"ok: ...\" or \"missing: ...\" with what to do.  It prints
nothing and asks Workbench with a 5 second limit per request."
  (let ((lines nil))
    (cl-flet ((check (pass good bad)
                (push (format "%s %s" (if pass "ok:" "missing:") (if pass good bad))
                      lines)
                nil))
      (check (emacs-os-commander--find-token emacs-os-commander-token-login)
             "the agent token has an auth-source entry"
             (format "no auth-source entry for %s: wb server token add %s"
                     emacs-os-commander-token-login
                     emacs-os-commander-token-login))
      (check (emacs-os-commander--user-token-p)
             "the delegate token has an auth-source entry"
             (format "no entry for %s: wb server token add NAME --as-user"
                     emacs-os-commander-user-token-login))
      (let* ((answer (and (emacs-os-commander--user-token-p)
                          (emacs-os-commander--request-now
                           "/api/v1/thread/new?profiles=1" t)))
             (json (cdr answer))
             (profiles (alist-get 'profiles json)))
        (check (eql (car answer) 200)
               "Workbench answers the delegate token"
               "Workbench does not answer GET /api/v1/thread/new (is it running, is New chat on, is the entry a delegate token?)")
        (check (and (eql (car answer) 200) (assq 'profiles json))
               "this Workbench lists sandbox profiles"
               "this Workbench is from before sandboxed conversations: update it")
        (dolist (entry profiles)
          (check (alist-get 'ok entry)
                 (format "profile %s can run" (alist-get 'profile entry))
                 (format "profile %s cannot run: %s" (alist-get 'profile entry)
                         (or (alist-get 'why entry) "no reason given")))))
      (check (emacs-os-commander--sandbox-honoured-p)
             "this Emacs's emacs-os-mcp honours the private mark"
             "emacs-os-mcp does not honour the private mark: update it, or the sandbox buffers can be read out to the orchestrator"))
    (nreverse lines)))

;;;###autoload
(defun emacs-os-commander-verify ()
  "Check the commander's setup for sandboxed conversations, and say so.
Print one line per check; return non-nil only when all pass.  A line
that fails says what is missing.  From Lisp, use
`emacs-os-commander-verify-lines' for the lines."
  (interactive)
  (let* ((lines (emacs-os-commander-verify-lines))
         (ok (not (seq-some (lambda (line) (string-prefix-p "missing:" line))
                            lines))))
    (when (called-interactively-p 'interactive)
      (message "%s" (string-join lines "\n")))
    ok))

;;;; Away from the computer

;; While you are away from the terminal, Workbench sends the
;; orchestrator's questions and notices to your phone.  Only you may say
;; so: the delegate token speaks as you, and the agent token may not.
;; Workbench takes nothing else the commander sends as a sign of where
;; you are: its lines go with the agent token, which never marks you
;; away or back.  Typing in the orchestrator's terminal brings you back
;; too, and the header does not see that until the next /away or /back.

(defun emacs-os-commander--away-segment ()
  "Return the header's note that you are away, or \"\"."
  (if emacs-os-commander--away-flag
      (propertize "   away" 'face 'warning
                  'help-echo "Questions and notices go to your phone: /back")
    ""))

(defun emacs-os-commander--away-error (status json)
  "Return a line describing a failed away request with STATUS and JSON.
A Workbench without away refuses any body but {} with 400 \"active is
{}\": it never marks anyone away from it."
  (cond
   ((emacs-os-commander--old-workbench-p status json t)
    "This Workbench cannot mark you away or back yet")
   ((and (eql status 400) (equal (alist-get 'error json) "active is {}"))
    "This Workbench cannot mark you away or back yet")
   (t (emacs-os-commander--error-text status json t))))

(defun emacs-os-commander--away-text (want away)
  "Return the line for an answered away change.
WANT is non-nil when you said you are away; AWAY is Workbench's answer."
  (cond
   ((and want away)
    "Away: the orchestrator's questions and notices go to your phone; /back when you return")
   (want "Workbench did not mark you away")
   (away "Workbench still has you away")
   (t "Back at the computer: questions and notices stay here")))

(defun emacs-os-commander--away-set (buffer want status json report)
  "Show in BUFFER the answer STATUS and JSON to an away change.
WANT is non-nil when you said you are away.  REPORT is called with the
line to show and non-nil when it failed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (eql status 200))
          (funcall report (emacs-os-commander--away-error status json) t)
        ;; Only a Workbench with away answers 200 to {away}: without
        ;; `away' in the answer, take it as done.
        (let ((away (if (assq 'away json)
                        (and (alist-get 'away json) t)
                      (and want t))))
          (setq emacs-os-commander--away-flag away)
          (force-mode-line-update)
          (funcall report (emacs-os-commander--away-text want away)
                   (not (eq away (and want t)))))))))

(defun emacs-os-commander--set-away (want report)
  "Tell Workbench you are away when WANT is non-nil, else back.
REPORT is called in the commander buffer with a line and non-nil when
it failed.  Without a delegate token, it says how to make one.  Refused
while emacs-os-mcp drives Emacs: only you say where you are."
  (let ((buffer (current-buffer)))
    (condition-case err
        (progn
          (emacs-os-commander--check-owner "say where you are")
          (emacs-os-commander--request
           "POST" "/api/v1/active" `((away . ,(if want t :false)))
           (lambda (status json)
             (emacs-os-commander--away-set buffer want status json report))
           t))
      (error (funcall report (error-message-string err) t)))))

;;;###autoload
(defun emacs-os-commander-away ()
  "Tell Workbench you are away from the computer.
Its orchestrator's questions and notices then go to your phone, until
\\[emacs-os-commander-back] or until you type in the orchestrator's terminal.
This needs the delegate token: see `emacs-os-commander-user-token-login'."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--set-away t #'emacs-os-commander--report-message)))

;;;###autoload
(defun emacs-os-commander-back ()
  "Tell Workbench you are back at the computer.
Its orchestrator's questions and notices then stay at the computer.
This needs the delegate token: see `emacs-os-commander-user-token-login'."
  (interactive)
  (with-current-buffer (emacs-os-commander-buffer)
    (emacs-os-commander--set-away nil #'emacs-os-commander--report-message)))

;;;; Transcript

;; The transcript is read from the buffer, not from the chat: sent input
;; is the text comint leaves without a `field' before a `boundary'
;; newline, output has the `output' field, and the faces the commander
;; puts on its prompt and on the reply mark tell the rest apart.  Text
;; without a field elsewhere (the banner, unsent input) is left out.

(defconst emacs-os-commander--transcript-buffer-name
  "*emacs-os commander transcript*"
  "Name of the buffer `emacs-os-commander-transcript-buffer' fills.")

(defun emacs-os-commander--face-p (face value)
  "Return t if FACE is VALUE, a `font-lock-face' value, or one of its faces."
  (and (if (listp value) (memq face value) (eq face value)) t))

(defun emacs-os-commander--all-face-p (string face)
  "Return t if STRING is not empty and every character of it has FACE."
  (let ((pos 0)
        (len (length string))
        (all (> (length string) 0)))
    (while (and all (< pos len))
      (setq all (emacs-os-commander--face-p
                 face (get-text-property pos 'font-lock-face string))
            pos (next-single-property-change pos 'font-lock-face string len)))
    all))

(defun emacs-os-commander--strip-prompt (string)
  "Return STRING without the commander's prompts in it."
  (let ((pos 0)
        (len (length string))
        (parts nil))
    (while (< pos len)
      (let ((next (next-single-property-change pos 'font-lock-face string len)))
        (unless (emacs-os-commander--face-p
                 'emacs-os-commander-prompt
                 (get-text-property pos 'font-lock-face string))
          (push (substring string pos next) parts))
        (setq pos next)))
    (apply #'concat (nreverse parts))))

(defun emacs-os-commander--transcript-output (string)
  "Return the transcript items of STRING, the commander's output.
Each item is (KIND . LINE): KIND is `reply' for a line of a reply,
`note' for any other line and `blank' for an empty one.  A reply
starts at the reply mark and goes on over the lines indented under
it, up to its dim footer."
  (let ((lines (split-string (emacs-os-commander--strip-prompt string) "\n"))
        (in-reply nil)
        (items nil))
    ;; The last element is what followed the last newline: the prompt's
    ;; line, empty once the prompt is gone.
    (when (string-empty-p (car (last lines)))
      (setq lines (butlast lines)))
    (dolist (line lines)
      (let ((kind
             (cond
              ((and (string-prefix-p "◆ " line)
                    (emacs-os-commander--face-p
                     'emacs-os-commander-accent
                     (get-text-property 0 'font-lock-face line)))
               'reply)
              ((and in-reply
                    (string-prefix-p "  " line)
                    (not (emacs-os-commander--all-face-p
                          line 'emacs-os-commander-dim)))
               'reply)
              ((string-blank-p line) 'blank)
              (t 'note))))
        (setq in-reply (eq kind 'reply))
        (push (cons kind line) items)))
    (nreverse items)))

(defun emacs-os-commander--transcript-items (end)
  "Return the conversation in the current buffer up to END as items.
Each item is (KIND . TEXT): KIND is `request' for a line that was
sent, the rest as for `emacs-os-commander--transcript-output'."
  (let ((pos (point-min))
        (items nil))
    (while (< pos end)
      (let ((field (get-text-property pos 'field))
            (next (next-single-property-change pos 'field nil end)))
        (cond
         ((eq field 'output)
          (setq items (nconc (nreverse (emacs-os-commander--transcript-output
                                        (buffer-substring pos next)))
                             items)))
         ;; Sent input; the banner and unsent input have no boundary.
         ((and (null field) (eq (get-text-property next 'field) 'boundary))
          (let ((text (string-trim (buffer-substring-no-properties pos next))))
            (unless (string-empty-p text)
              (push (cons 'request text) items)))))
        (setq pos next)))
    (nreverse items)))

(defun emacs-os-commander--org-escape (line)
  "Return LINE, made safe from being read as an Org heading or keyword.
Such a line gets a zero-width space in front, as the Org manual advises."
  (if (string-match-p "\\`\\(\\*+ \\|[ \t]*#\\+\\)" line)
      (concat "​" line)
    line))

(defun emacs-os-commander--org-wrap (mark text)
  "Return TEXT with the Org emphasis MARK around it, outside its blanks."
  (if (and (string-match "\\`\\([ \t]*\\)\\(.*?\\)\\([ \t]*\\)\\'" text)
           (not (string-empty-p (match-string 2 text))))
      (concat (match-string 1 text) mark (match-string 2 text) mark
              (match-string 3 text))
    text))

(defun emacs-os-commander--org-reply-line (line)
  "Return LINE, a line of a reply as shown, as a line of Org.
The mark or indentation in front goes; bullets become \"- \", code
becomes ~code~ and bold *bold*, as the faces on LINE say."
  (let* ((body (substring line (min 2 (length line))))
         (len (length body))
         (pos 0)
         (parts nil))
    (while (< pos len)
      (let ((next (next-single-property-change pos 'font-lock-face body len))
            (face (get-text-property pos 'font-lock-face body)))
        (let ((part (substring-no-properties body pos next)))
          (push (cond
                 ((emacs-os-commander--face-p 'emacs-os-commander-code face)
                  (emacs-os-commander--org-wrap
                   (if (string-search "~" part) "=" "~") part))
                 ((emacs-os-commander--face-p 'bold face)
                  (emacs-os-commander--org-wrap "*" part))
                 (t part))
                parts))
        (setq pos next)))
    (emacs-os-commander--org-escape
     (replace-regexp-in-string
      "\\`\\([ \t]*\\)• " "\\1- "
      (string-trim-right (apply #'concat (nreverse parts)))))))

(defun emacs-os-commander--transcript-lines (item org)
  "Return the lines of transcript ITEM, as Org when ORG is non-nil.
A request starts with an empty line: `emacs-os-commander--transcript-join'
keeps one between requests."
  (let ((text (cdr item)))
    (pcase (car item)
      ('request
       (if org
           (let ((lines (split-string text "\n")))
             `(""
               ,(string-join (delete "" (list "*"
                                              (string-trim emacs-os-commander-prompt)
                                              (car lines)))
                             " ")
               ,@(mapcar #'emacs-os-commander--org-escape (cdr lines))))
         (list "" (concat emacs-os-commander-prompt text))))
      ('reply
       (list (if org
                 (emacs-os-commander--org-reply-line text)
               (string-trim-right (substring-no-properties text)))))
      ('note
       (list (if org
                 (emacs-os-commander--org-escape
                  (string-trim (substring-no-properties text)))
               (string-trim-right (substring-no-properties text)))))
      (_ (list "")))))

(defun emacs-os-commander--transcript-join (lines)
  "Return LINES as text, with no empty line twice in a row or at the ends."
  (let ((out nil))
    (dolist (line lines)
      (unless (and (string-empty-p line)
                   (or (null out) (string-empty-p (car out))))
        (push line out)))
    (while (and out (string-empty-p (car out)))
      (pop out))
    (if out
        (concat (string-join (nreverse out) "\n") "\n")
      "")))

(defun emacs-os-commander--transcript-end ()
  "Return where the conversation in the current buffer ends.
That is the process mark: what is typed after it was not sent."
  (let ((proc (emacs-os-commander--process)))
    (if proc
        (marker-position (process-mark proc))
      (point-max))))

(defun emacs-os-commander--transcript-text (org &optional end)
  "Return the conversation in the current buffer, as Org when ORG.
In Org each request is a heading, the reply follows it and notes are
plain lines; otherwise the text is as shown.  The banner is left out.
END, a position, stops it there instead of at the process mark."
  (when emacs-os-commander--sandbox
    (user-error "A sandboxed conversation is not copied out of its buffer"))
  (emacs-os-commander--transcript-join
   (mapcan (lambda (item) (emacs-os-commander--transcript-lines item org))
           (emacs-os-commander--transcript-items
            (or end (emacs-os-commander--transcript-end))))))

(defun emacs-os-commander--transcript-source ()
  "Return the commander buffer to take a transcript of, or signal.
A sandbox buffer is never copied out: its text is untrusted, and a
copy would lose the mark that keeps it from the orchestrator."
  (when emacs-os-commander--sandbox
    (user-error "A sandboxed conversation is not copied out of its buffer"))
  (cond ((derived-mode-p 'emacs-os-commander-mode) (current-buffer))
        ((get-buffer emacs-os-commander-buffer-name))
        (t (user-error "No commander buffer: M-x emacs-os-commander opens one"))))

(defun emacs-os-commander--transcript-default-file ()
  "Return the default transcript file, named after the current minute."
  (expand-file-name
   (format-time-string "emacs-os-commander-%Y-%m-%d-%H%M.org")
   emacs-os-commander-transcript-directory))

(defun emacs-os-commander--transcript-file (file)
  "Return FILE expanded in `emacs-os-commander-transcript-directory'.
FILE nil or empty means the default file; a directory means the
default name in it."
  (let ((default (emacs-os-commander--transcript-default-file)))
    (if (or (null file) (string-empty-p file))
        default
      (let ((file (expand-file-name file emacs-os-commander-transcript-directory)))
        (if (file-directory-p file)
            (expand-file-name (file-name-nondirectory default) file)
          file)))))

(defun emacs-os-commander--read-transcript-file ()
  "Read the file to save the transcript to, offering the default one."
  (emacs-os-commander--transcript-source)
  (let ((default (emacs-os-commander--transcript-default-file)))
    (read-file-name (format-prompt "Save transcript to"
                                   (file-name-nondirectory default))
                    (file-name-directory default) default)))

(defun emacs-os-commander--write-transcript (text file)
  "Write TEXT to FILE as UTF-8, replacing what FILE held."
  (with-temp-buffer
    (insert text)
    (let ((coding-system-for-write 'utf-8-unix))
      (write-region nil nil file nil 'silent))))

(defun emacs-os-commander--save-transcript (file end report)
  "Save the conversation up to END to FILE; return FILE once written.
FILE is as for `emacs-os-commander--transcript-file'; it gets Org
unless its name ends in something other than .org.  END nil means the
process mark.  Ask before overwriting a file.  REPORT is called with
a line saying what happened and non-nil when it failed."
  (let* ((file (emacs-os-commander--transcript-file file))
         (text (emacs-os-commander--transcript-text
                (string-suffix-p ".org" file t) end)))
    (cond
     ((string-empty-p text)
      (funcall report "Nothing to save yet" nil)
      nil)
     ((and (file-exists-p file)
           (not (y-or-n-p (format "File %s exists; overwrite? "
                                  (abbreviate-file-name file)))))
      (funcall report "Not saved" nil)
      nil)
     (t
      (emacs-os-commander--write-transcript text file)
      (funcall report (format "Saved the transcript to %s"
                              (abbreviate-file-name file))
               nil)
      file))))

;;;###autoload
(defun emacs-os-commander-save-transcript (&optional file)
  "Save the conversation shown in the commander to FILE.
FILE gets Org when its name ends in .org: a heading for each request
with the reply below it, notes as plain lines.  Any other name gets
the text as shown.  The banner is left out.  Interactively, ask for
FILE; nil means emacs-os-commander-YYYY-MM-DD-HHMM.org in
`emacs-os-commander-transcript-directory'.  An existing file is
overwritten only when you say so.  Return FILE once written, or nil."
  (interactive (list (emacs-os-commander--read-transcript-file)))
  (with-current-buffer (emacs-os-commander--transcript-source)
    (emacs-os-commander--save-transcript
     file nil #'emacs-os-commander--report-message)))

;;;###autoload
(defun emacs-os-commander-transcript-buffer ()
  "Show the conversation in the commander as Org text, without saving it.
The buffer is not visiting a file; \\[write-file] saves it."
  (interactive)
  (let ((text (with-current-buffer (emacs-os-commander--transcript-source)
                (emacs-os-commander--transcript-text t)))
        (buffer nil))
    (when (string-empty-p text)
      (user-error "Nothing in the commander yet"))
    (setq buffer (get-buffer-create emacs-os-commander--transcript-buffer-name))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert text))
      (org-mode)
      (setq default-directory
            (file-name-as-directory
             (expand-file-name emacs-os-commander-transcript-directory)))
      (goto-char (point-min)))
    (pop-to-buffer buffer)
    buffer))

;;;; Commands typed at the prompt

(defconst emacs-os-commander--commands
  '(("/help" emacs-os-commander--cmd-help "list these commands")
    ("/status" emacs-os-commander--cmd-status "check whether the orchestrator listens")
    ("/start" emacs-os-commander--cmd-start "launch the orchestrator in tmux")
    ("/cancel" emacs-os-commander--cmd-cancel
     "stop waiting for replies; the orchestrator keeps working")
    ("/model" emacs-os-commander--cmd-model
     "set the orchestrator's model from its next turn; alone, pick one" "[NAME]")
    ("/effort" emacs-os-commander--cmd-effort
     "set its effort (low ... max); alone, pick a level" "[LEVEL]")
    ("/mode" emacs-os-commander--cmd-mode
     "set its permission mode (bypass needs a delegate token); alone, pick one" "[MODE]")
    ("/usage" emacs-os-commander--cmd-usage
     "show how full its context is and how close its rate limits are")
    ("/compact" emacs-os-commander--cmd-compact
     "compact the orchestrator's context; TEXT says what the summary must keep"
     "[TEXT]")
    ("/new" emacs-os-commander--cmd-new
     "start a new conversation here; TEXT is its first message (needs a delegate token)"
     "[TEXT]")
    ("/resume" emacs-os-commander--cmd-resume
     "switch to another of this directory's conversations; alone, pick one; current goes back (needs a delegate token)"
     "[ID]")
    ("/who" emacs-os-commander--cmd-who
     "say which door this is: the orchestrator (your own Emacs) or a sandbox, and what it reaches")
    ("/sandbox" emacs-os-commander--cmd-sandbox
     "start a conversation with a sandboxed agent (a profile such as mail or browse), in a buffer of its own; alone, pick a profile (needs a delegate token)"
     "[PROFILE [TEXT]]")
    ("/answer" emacs-os-commander--cmd-answer
     "answer its question or permission prompt (needs a delegate token)")
    ("/away" emacs-os-commander--cmd-away
     "tell Workbench you're away: its questions go to your phone (needs a delegate token)")
    ("/back" emacs-os-commander--cmd-back
     "tell Workbench you're back at the computer (needs a delegate token)")
    ("/save" emacs-os-commander--cmd-save
     "save the conversation (text, or Org for .org); alone, to a dated .org"
     "[FILE]")
    ("/clear" emacs-os-commander--cmd-clear "clear the buffer"))
  "The commander's own commands: (NAME FUNCTION HELP [ARGS]).
FUNCTION is called with the rest of the line, or nil when there is none.
ARGS, when present, is how `/help' shows the arguments.  The ones that
need a delegate token say so; see `emacs-os-commander-user-token-login'.")

(defun emacs-os-commander--cmd-help (&optional _arg)
  "Print the commander's own commands and its keys."
  (emacs-os-commander--emit
   (concat
    (mapconcat (lambda (c)
                 (concat (propertize (format "  %-16s " (string-join
                                                         (delq nil (list (car c) (nth 3 c)))
                                                         " "))
                                     'font-lock-face 'emacs-os-commander-code)
                         (propertize (nth 2 c) 'font-lock-face 'emacs-os-commander-dim)))
               emacs-os-commander--commands "\n")
    "\n"
    (propertize
     (substitute-command-keys
      (concat "  Anything else goes to the orchestrator.\n"
              "  \\<emacs-os-commander-mode-map>\\[emacs-os-commander-interrupt]"
              " interrupts it (Escape too, while it thinks);"
              " M-p / M-n walk the history.\n"
              "  \\[emacs-os-commander-answer] answers its prompts, as /answer does.\n"
              "  /sandbox PROFILE opens a sandboxed agent in a buffer of its own;"
              " its replies are untrusted text.\n"
              "  From any buffer, M-x emacs-os-commander-send-region,"
              " -send-buffer and -send-file ask about it.\n"
              "  While it is hidden, the mode line counts unseen replies:"
              " click it, or M-x emacs-os-commander-show-unseen.\n"
              "  M-x emacs-os-commander-transcript-buffer shows the"
              " conversation as Org.\n"))
     'font-lock-face 'emacs-os-commander-dim))))

(defun emacs-os-commander--cmd-status (&optional _arg)
  "Print whether a driver listens.
A request that cannot be sent (no token) is reported as an error."
  (condition-case err
      (emacs-os-commander--refresh-health
       (lambda ()
         (emacs-os-commander--note
          (pcase emacs-os-commander--health
            ('listening (format "  listening: %s"
                                (emacs-os-commander--driver-label
                                 (alist-get 'driver emacs-os-commander--listener))))
            ('idle "  The chat is up, but no session listens: /start")
            (_ (emacs-os-commander--error-text nil nil))))))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--cmd-start (&optional _arg)
  "Launch the orchestrator and say how to watch it."
  (emacs-os-commander--note (emacs-os-commander-start-orchestrator)))

(defun emacs-os-commander--cmd-cancel (&optional _arg)
  "Stop waiting for replies; the orchestrator keeps working."
  (emacs-os-commander-cancel))

(defun emacs-os-commander--cmd-clear (&optional _arg)
  "Clear the buffer and print the banner again."
  (let ((inhibit-read-only t))
    (erase-buffer))
  (emacs-os-commander--insert-banner)
  ;; `erase-buffer' left the process mark before the banner; output and
  ;; the next input start after it.
  (set-marker (process-mark (emacs-os-commander--process)) (point))
  (emacs-os-commander--emit ""))

(defun emacs-os-commander--prompt-change (field arg)
  "Set FIELD of the orchestrator to ARG, or pick it; report in the buffer."
  (condition-case err
      (emacs-os-commander--change field arg #'emacs-os-commander--report-note)
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--cmd-model (&optional arg)
  "Set the orchestrator's model to ARG, or pick one when ARG is nil."
  (emacs-os-commander--prompt-change 'model arg))

(defun emacs-os-commander--cmd-effort (&optional arg)
  "Set the orchestrator's effort to ARG, or pick one when ARG is nil."
  (emacs-os-commander--prompt-change 'effort arg))

(defun emacs-os-commander--cmd-answer (&optional _arg)
  "Answer the orchestrator's question or permission prompt; report here."
  (condition-case err
      (emacs-os-commander--answer #'emacs-os-commander--report-note)
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--cmd-new (&optional arg)
  "Start a new conversation with ARG as its first message, or read one."
  (condition-case err
      (emacs-os-commander--new arg)
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--cmd-sandbox (&optional arg)
  "Start a sandboxed conversation: ARG is a profile, then its first message."
  (condition-case err
      (let ((note (emacs-os-commander--sandbox-start arg)))
        (when (and note (not emacs-os-commander--sandbox))
          (emacs-os-commander--report-note note nil)))
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--cmd-compact (&optional arg)
  "Compact the orchestrator's context, keeping what ARG asks for.
Report in the buffer.  ARG, when non-nil, goes to Workbench as the
summary's instructions."
  (emacs-os-commander--compact arg #'emacs-os-commander--report-note))

(defun emacs-os-commander--cmd-usage (&optional _arg)
  "Print how full the orchestrator's context is and its rate limits."
  (emacs-os-commander--show-usage #'emacs-os-commander--report-note))


(defun emacs-os-commander--cmd-mode (&optional arg)
  "Set the orchestrator's permission mode to ARG, or pick one if nil."
  (condition-case err
      (emacs-os-commander--change-mode arg #'emacs-os-commander--report-note)
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--cmd-resume (&optional arg)
  "Switch to the conversation ARG, or pick one when ARG is nil."
  (condition-case err
      (emacs-os-commander--resume arg #'emacs-os-commander--report-note)
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--cmd-away (&optional _arg)
  "Tell Workbench you are away from the computer; report in the buffer."
  (emacs-os-commander--set-away t #'emacs-os-commander--report-note))

(defun emacs-os-commander--cmd-back (&optional _arg)
  "Tell Workbench you are back at the computer; report in the buffer."
  (emacs-os-commander--set-away nil #'emacs-os-commander--report-note))

(defun emacs-os-commander--cmd-save (&optional arg)
  "Save the conversation before this line to ARG, or the default file.
Report in the buffer."
  (condition-case err
      (emacs-os-commander--save-transcript
       arg (marker-position comint-last-input-start)
       #'emacs-os-commander--report-note)
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defconst emacs-os-commander--free-text-commands
  '(emacs-os-commander--cmd-compact emacs-os-commander--cmd-new
    emacs-os-commander--cmd-sandbox)
  "Command functions that get the rest of their line as it was typed.
The others get its words joined by single spaces.")

(defun emacs-os-commander--input-sender (_proc input)
  "Handle INPUT typed at the prompt: a command or a request."
  (let ((text (string-trim input)))
    (cond
     ((string-empty-p text) (emacs-os-commander--emit ""))
     ((string-prefix-p "/" text)
      (let* ((words (split-string text))
             (cmd (assoc (car words) emacs-os-commander--commands))
             (arg (if (memq (nth 1 cmd) emacs-os-commander--free-text-commands)
                      ;; Free text keeps its layout: lines and spacing.
                      (let ((rest (string-trim
                                   (substring text (length (car words))))))
                        (and (not (string-empty-p rest)) rest))
                    (and (cdr words) (string-join (cdr words) " ")))))
        (cond
         ((and cmd emacs-os-commander--sandbox
               (memq (nth 1 cmd) emacs-os-commander--sandbox-refused))
          (emacs-os-commander--note
           (format "  %s is for the commander's own buffer, not sandbox %s"
                   (car cmd) emacs-os-commander--sandbox)
           'emacs-os-commander-error))
         ((and cmd (emacs-os-commander--sandbox-unbound-p)
               (memq (nth 1 cmd) emacs-os-commander--sandbox-needs-thread))
          (emacs-os-commander--sandbox-unbound-note))
         (cmd
            (funcall (nth 1 cmd) arg))
         (t
          (emacs-os-commander--note (format "Unknown command %s: /help lists them"
                                            (car (split-string text)))
                                    'emacs-os-commander-error)))))
     ((emacs-os-commander--sandbox-unbound-p)
      (emacs-os-commander--sandbox-unbound-note))
     (t (emacs-os-commander--send text)))))

;;;; The orchestrator's session

(defun emacs-os-commander--tmux-running-p ()
  "Return t if the orchestrator's tmux session exists."
  (and (executable-find "tmux")
       (eql 0 (call-process "tmux" nil nil nil "has-session" "-t"
                            emacs-os-commander-tmux-session))))

;;;###autoload
(defun emacs-os-commander-start-orchestrator ()
  "Launch the orchestrator in tmux in its directory; return a note.
Does nothing when its tmux session already runs."
  (interactive)
  (let ((note
         (cond
          ((not (executable-find "tmux")) "tmux is not installed")
          ((emacs-os-commander--tmux-running-p)
           (format "Already running: tmux attach -t %s"
                   emacs-os-commander-tmux-session))
          ((not (file-directory-p emacs-os-commander-directory))
           (format "No orchestrator directory %s" emacs-os-commander-directory))
          ((eql 0 (apply #'call-process "tmux" nil nil nil
                         "new-session" "-d" "-s" emacs-os-commander-tmux-session
                         "-c" (expand-file-name emacs-os-commander-directory)
                         emacs-os-commander-orchestrator-command))
           (format "Started; watch or answer its prompts with: tmux attach -t %s"
                   emacs-os-commander-tmux-session))
          (t "tmux failed to start the orchestrator"))))
    (when (called-interactively-p 'interactive)
      (message "%s" note))
    note))

(defun emacs-os-commander--stop-waiting ()
  "Drop the pending waits of this buffer; return t if there were any."
  (setq emacs-os-commander--generation (1+ emacs-os-commander--generation))
  (when (> emacs-os-commander--pending 0)
    (setq emacs-os-commander--pending 1)
    (emacs-os-commander--set-pending -1)
    t))

(defun emacs-os-commander--this-buffer ()
  "Return the commander buffer to act in, or signal a `user-error'.
That is the current buffer in the commander, else the commander's own
buffer: the waits and the conversation picked are that buffer's."
  (cond ((derived-mode-p 'emacs-os-commander-mode) (current-buffer))
        ((get-buffer emacs-os-commander-buffer-name))
        (t (user-error "No commander buffer: M-x emacs-os-commander opens one"))))

(defun emacs-os-commander-cancel ()
  "Stop waiting for replies in the commander; the orchestrator keeps working."
  (interactive)
  (with-current-buffer (emacs-os-commander--this-buffer)
    (when (emacs-os-commander--stop-waiting)
      (emacs-os-commander--note "  Stopped waiting.  Replies still reach the web app."))))

(defun emacs-os-commander--interrupt-text (status json &optional as-user target)
  "Return (NOTE . STOP) for an interrupt answered with STATUS and JSON.
NOTE is the line to show; STOP non-nil means stop waiting for replies.
AS-USER non-nil means it went with the delegate token, and TARGET is
the alist it named.  Call it in the commander buffer.  Workbench's
answer is {stopped, answered, thread}: `answered' false means the
conversation's host did not answer in time, and may still stop the
turn and say so in a reply, so the wait goes on; `stopped' false with
the host answering means nothing was stopped, which need not mean
nothing runs, so the wait goes on too."
  (cond
   ((eql status 200)
    (cond
     ((alist-get 'stopped json) '("  Interrupted." . t))
     ((and (assq 'answered json) (not (alist-get 'answered json)))
      '("  Workbench's host didn't answer in time; the turn may still stop, and its reply says so.  If this keeps happening, the orchestrator's plugin predates the interrupt: /reload-plugins in its session (or restart it)." . nil))
     (t '("  Nothing was stopped: no turn was running, or it could not be stopped (/cancel stops waiting)." . nil))))
   ;; The interrupt itself answers no_thread, never not_found.
   ((emacs-os-commander--old-workbench-p status json as-user)
    '("  This Workbench cannot interrupt yet; it keeps working and replies still reach the web app." . t))
   (t (cons (concat "  " (emacs-os-commander--error-text
                          status json as-user target))
            t))))

(defun emacs-os-commander--interrupted (buffer note request generation
                                               &optional failed)
  "Report NOTE, (TEXT . STOP), for the interrupt of REQUEST in BUFFER.
REQUEST is the `emacs-os-commander--pending-target' that was pending
when the interrupt was sent, or nil, and GENERATION the value of
`emacs-os-commander--generation' then.  Only while that request is
still the one pending does TEXT go in the buffer, with the waits
dropped when STOP is non-nil; otherwise its reply came meanwhile, a
prompt is up or a newer request waits, so TEXT goes to the echo area.
FAILED non-nil shows TEXT as an error."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (and request
                    (eq request emacs-os-commander--pending-target)
                    (= generation emacs-os-commander--generation)
                    (> emacs-os-commander--pending 0)))
          (message "%s" (string-trim (car note)))
        (when (cdr note)
          (emacs-os-commander--stop-waiting))
        (emacs-os-commander--note
         (car note) (and failed 'emacs-os-commander-error))))))

(defun emacs-os-commander-interrupt ()
  "Stop the orchestrator's current turn and stop waiting for its replies.
Workbench's chat ends the turn of the conversation the pending reply
is awaited from, whatever /resume or /new picked since; with nothing
pending, of the conversation lines go to: this directory's, or the one
picked.  With no turn running it does nothing.  Outside the commander,
it acts on the commander's buffer."
  (interactive)
  (with-current-buffer (emacs-os-commander--this-buffer)
    (when (and (> emacs-os-commander--pending 0)
               (not emacs-os-commander--pending-target))
      (setq emacs-os-commander--pending-target
            (list (emacs-os-commander--target) (emacs-os-commander--as-user-p))))
    (let* ((buffer (current-buffer))
           (generation emacs-os-commander--generation)
           (request (and (> emacs-os-commander--pending 0)
                         emacs-os-commander--pending-target))
           (target (if request
                       (car request)
                     (emacs-os-commander--target)))
           (as-user (if request
                        (cadr request)
                      (emacs-os-commander--as-user-p))))
      (cond
       ((not target)
        (message "%s" "The new conversation is still opening: interrupt it once it has"))
       ;; With none picked the target is the orchestrator's own.
       ((and (not request) (emacs-os-commander--sandbox-unbound-p))
        (message "No sandboxed conversation here to interrupt"))
       (t
        (condition-case err
            (emacs-os-commander--request
             "POST" "/api/v1/interrupt" target
             (lambda (status json)
               ;; url.el calls this in a buffer of its own: the note
               ;; reads the commander buffer's conversation.
               (when (buffer-live-p buffer)
                 (with-current-buffer buffer
                   (emacs-os-commander--interrupted
                    buffer
                    (emacs-os-commander--interrupt-text status json as-user target)
                    request generation (not (eql status 200))))))
             as-user)
          (error
           (emacs-os-commander--interrupted
            buffer (cons (concat "  " (error-message-string err)) t)
            request generation t))))))))

;;;; The buffer

(defun emacs-os-commander--logo-line (art text)
  "Return a banner line: ART in the accent face, then TEXT."
  (concat "   " (propertize art 'font-lock-face 'emacs-os-commander-accent)
          "   " text "\n"))

(defun emacs-os-commander--insert-banner ()
  "Insert the banner at point."
  (if emacs-os-commander--sandbox
      (emacs-os-commander--sandbox-insert-banner emacs-os-commander--sandbox)
  (let ((dir (abbreviate-file-name emacs-os-commander-directory)))
    (insert
     "\n"
     (emacs-os-commander--logo-line
      "╲   " (propertize "emacs-os" 'font-lock-face 'emacs-os-commander-title))
     (emacs-os-commander--logo-line
      " ╲  " (propertize "commander" 'font-lock-face 'emacs-os-commander-accent))
     (emacs-os-commander--logo-line
      " ╱╲ " (propertize (format "orchestrator  %s" dir)
                         'font-lock-face 'emacs-os-commander-dim))
     (emacs-os-commander--logo-line
      "╱  ╲" (propertize (format "emacs %s  ·  %s"
                                 emacs-version (format-time-string "%a %e %b %H:%M"))
                         'font-lock-face 'emacs-os-commander-dim))
     "\n"
     (propertize "   Type to talk to the orchestrator.  /help for the rest.\n\n"
                 'font-lock-face 'emacs-os-commander-dim)))))

(defvar-keymap emacs-os-commander-mode-map
  :parent comint-mode-map
  ;; Both replace comint's own keys on purpose: there is no subjob to
  ;; interrupt, and C-c C-a answers ("a") where comint moves to the
  ;; process mark (C-a still goes to the line's start, after the prompt).
  "C-c C-c" #'emacs-os-commander-interrupt
  "C-c C-a" #'emacs-os-commander-answer
  ;; Escape interrupts only while a reply is pending; otherwise it stays
  ;; the ESC prefix.  Graphical frames only: a terminal sends ESC itself.
  "<escape>" `(menu-item "" emacs-os-commander-interrupt
                         :filter ,(lambda (cmd)
                                    (and (> emacs-os-commander--pending 0) cmd))))

(define-derived-mode emacs-os-commander-mode comint-mode "Commander"
  "Major mode of the emacs-os commander.
Each line goes to the Workbench orchestrator; its replies are printed
like a command's output.  \\[emacs-os-commander-interrupt] stops the orchestrator's
turn, as does Escape while a reply is pending.  \\[emacs-os-commander-answer] answers
its questions and permission prompts, with a delegate token.  These
two keys replace comint's `comint-interrupt-subjob', with no subjob to
interrupt here, and `comint-bol-or-process-mark': \\[move-beginning-of-line]
still goes to the start of the input, after the prompt.

\\{emacs-os-commander-mode-map}"
  (setq-local comint-prompt-read-only t
              comint-use-prompt-regexp nil
              comint-process-echoes nil
              comint-input-sender #'emacs-os-commander--input-sender
              comint-input-ignoredups t
              comint-input-ring-file-name emacs-os-commander-history-file
              header-line-format '(:eval (emacs-os-commander--header))
              left-margin-width 1
              truncate-lines nil
              word-wrap t)
  (when emacs-os-commander-history-file
    (comint-read-input-ring t))
  (add-hook 'kill-buffer-hook #'emacs-os-commander--on-kill nil t))

(defun emacs-os-commander--on-kill ()
  "Save the history, stop the spinner and the stream when the buffer goes.
The unseen count leaves the mode lines too."
  (emacs-os-commander--stream-close)
  (emacs-os-commander--asks-stream-close)
  (if emacs-os-commander--sandbox
      ;; The mode line's count belongs to the commander's own buffer.
      (when (eq emacs-os-commander--unseen-buffer (current-buffer))
        (emacs-os-commander--unseen-clear))
    (emacs-os-commander--unseen-uninstall))
  (when emacs-os-commander--spinner-timer
    (cancel-timer emacs-os-commander--spinner-timer))
  (when (and emacs-os-commander-history-file (not emacs-os-commander--sandbox))
    (comint-write-input-ring)))

(defun emacs-os-commander--setup (buffer)
  "Start the commander in BUFFER: its process, banner and prompt."
  (with-current-buffer buffer
    (emacs-os-commander-mode)
    (let ((proc (make-pipe-process :name "emacs-os-commander" :buffer buffer
                                   :noquery t)))
      (emacs-os-commander--insert-banner)
      (set-marker (process-mark proc) (point))
      (emacs-os-commander--emit "")
      (emacs-os-commander--refresh-mode))
    (emacs-os-commander--unseen-install)
    (emacs-os-commander--stream-open buffer)
    (emacs-os-commander--asks-stream-open buffer)))

;;;###autoload
(defun emacs-os-commander-buffer ()
  "Return the commander buffer, starting it if needed.
Suits `initial-buffer-choice'."
  (let ((buffer (get-buffer-create emacs-os-commander-buffer-name)))
    (unless (comint-check-proc buffer)
      (emacs-os-commander--setup buffer))
    buffer))

;;;###autoload
(defun emacs-os-commander ()
  "Show the emacs-os commander."
  (interactive)
  (pop-to-buffer-same-window (emacs-os-commander-buffer)))

;;;###autoload
(defun emacs-os-commander-toggle ()
  "Show the emacs-os commander, or hide it if it is already selected.
If the commander is in another window, select that window."
  (interactive)
  (let* ((buffer (get-buffer emacs-os-commander-buffer-name))
         (window (and buffer (get-buffer-window buffer))))
    (cond ((eq window (selected-window)) (quit-window))
          (window (select-window window))
          (t (emacs-os-commander)))))

;;;; The drop-down

;; A Quake-style console.  On a graphical display the commander slides
;; down in a child frame laid over the top of the frame, with no mode
;; line, and slides back up; the windows under it keep their layout.  On
;; a text terminal it is a side window across the top instead.

(defvar emacs-os-commander--drop-frame nil
  "The child frame `emacs-os-commander-drop-down' shows the commander in.")

(defvar emacs-os-commander--drop-timer nil
  "Timer of the drop-down's slide in progress, or nil.")

(defun emacs-os-commander--root-frame ()
  "Return the selected frame, or the frame it is a child frame of."
  (let ((frame (selected-frame)))
    (while (frame-parent frame)
      (setq frame (frame-parent frame)))
    frame))

(defun emacs-os-commander--drop-height (parent)
  "Return the drop-down's height in pixels over frame PARENT."
  (let ((height emacs-os-commander-drop-down-height))
    (if (floatp height)
        (round (* height (frame-native-height parent)))
      (* height (frame-char-height parent)))))

(defun emacs-os-commander--drop-make (parent buffer)
  "Make the drop-down's child frame of PARENT, showing BUFFER."
  (let* ((frame (make-frame
                 `((parent-frame . ,parent)
                   (minibuffer . ,(minibuffer-window parent))
                   (name . "emacs-os commander")
                   (visibility . nil)
                   (undecorated . t)
                   (unsplittable . t)
                   (no-other-frame . t)
                   (skip-taskbar . t)
                   (desktop-dont-save . t)
                   (menu-bar-lines . 0)
                   (tool-bar-lines . 0)
                   (tab-bar-lines . 0)
                   (vertical-scroll-bars . nil)
                   (horizontal-scroll-bars . nil)
                   (internal-border-width . 0)
                   (child-frame-border-width . 1))))
         (window (frame-root-window frame)))
    (set-window-buffer window buffer)
    (set-window-dedicated-p window t)
    (set-window-parameter window 'mode-line-format 'none)
    frame))

(defun emacs-os-commander--drop-fit (frame parent)
  "Make FRAME as wide as frame PARENT and the drop-down's height tall."
  (let ((frame-resize-pixelwise t)
        (extra-width (- (frame-native-width frame) (frame-text-width frame)))
        (extra-height (- (frame-native-height frame)
                         (frame-text-height frame))))
    (set-frame-size frame
                    (max 1 (- (frame-native-width parent) extra-width))
                    (max 1 (- (emacs-os-commander--drop-height parent)
                              extra-height))
                    t)))

(defun emacs-os-commander--drop-move (frame top)
  "Put FRAME's top edge TOP pixels below its parent's top edge."
  (modify-frame-parameters frame `((left . 0) (top . (+ ,top)))))

(defun emacs-os-commander--drop-top (frame)
  "Return FRAME's top edge, in pixels below its parent's top edge."
  (cdr (frame-position frame)))

(defun emacs-os-commander--drop-slide (frame to &optional then)
  "Slide FRAME's top edge to TO pixels, then call THEN with no arguments.
It takes `emacs-os-commander-drop-down-duration' seconds, easing out."
  (when (timerp emacs-os-commander--drop-timer)
    (cancel-timer emacs-os-commander--drop-timer)
    (setq emacs-os-commander--drop-timer nil))
  (let ((from (emacs-os-commander--drop-top frame))
        (duration emacs-os-commander-drop-down-duration)
        (start (float-time)))
    (if (or (<= duration 0) (= from to))
        (progn (emacs-os-commander--drop-move frame to)
               (when then (funcall then)))
      (setq emacs-os-commander--drop-timer
            (run-with-timer
             0 (/ 1.0 60)
             (lambda ()
               (let* ((done (min 1.0 (/ (- (float-time) start) duration)))
                      (eased (- 1 (expt (- 1 done) 3))))
                 (when (frame-live-p frame)
                   (emacs-os-commander--drop-move
                    frame (round (+ from (* eased (- to from))))))
                 (when (or (>= done 1.0) (not (frame-live-p frame)))
                   (cancel-timer emacs-os-commander--drop-timer)
                   (setq emacs-os-commander--drop-timer nil)
                   (when (and then (frame-live-p frame))
                     (funcall then))))))))))

(defun emacs-os-commander--drop-show (buffer)
  "Slide the drop-down showing BUFFER in over the selected frame."
  (let* ((parent (emacs-os-commander--root-frame))
         (frame emacs-os-commander--drop-frame))
    (unless (and (frame-live-p frame) (eq (frame-parent frame) parent)
                 (frame-visible-p frame))
      (when (frame-live-p frame)
        (delete-frame frame))
      (setq frame (emacs-os-commander--drop-make parent buffer)
            emacs-os-commander--drop-frame frame))
    (emacs-os-commander--drop-fit frame parent)
    (unless (frame-visible-p frame)
      (emacs-os-commander--drop-move frame (- (frame-outer-height frame)))
      (make-frame-visible frame))
    (select-frame-set-input-focus frame)
    (with-current-buffer buffer
      (emacs-os-commander--seen (frame-root-window frame)))
    (emacs-os-commander--drop-slide frame 0)))

(defun emacs-os-commander--drop-hide (frame)
  "Give the focus back to FRAME's parent, slide FRAME away and delete it.
Deleted, not made invisible: a fresh child frame each time behaved
reliably on pgtk where reshowing a hidden one did not, and it costs
little, since the buffer stays."
  (when (eq frame (selected-frame))
    (select-frame-set-input-focus (frame-parent frame)))
  (emacs-os-commander--drop-slide
   frame (- (frame-outer-height frame))
   (lambda ()
     (when (eq frame emacs-os-commander--drop-frame)
       (setq emacs-os-commander--drop-frame nil))
     (delete-frame frame))))

(defun emacs-os-commander--drop-side-window (buffer)
  "Show BUFFER in a side window across the top, or put it away.
The drop-down on a text terminal, where it cannot overlay."
  (let ((window (get-buffer-window buffer)))
    (cond ((not (eq window (selected-window)))
           (select-window
            (or window
                (display-buffer-in-side-window
                 buffer
                 `((side . top) (slot . 0)
                   (window-height . ,emacs-os-commander-drop-down-height)
                   (preserve-size . (nil . t)))))))
          ((window-parameter window 'window-side) (delete-window window))
          (t (quit-window)))))

;;;###autoload
(defun emacs-os-commander-drop-down ()
  "Drop the emacs-os commander down over the top of the frame, or put it away.
Like a Quake console: it slides down over the windows, without a mode
line, `emacs-os-commander-drop-down-height' tall, and back up when it
is selected; the focus goes back where it was.  On a text terminal it
is a side window across the top instead."
  (interactive)
  (let ((buffer (emacs-os-commander-buffer))
        (frame emacs-os-commander--drop-frame))
    (cond ((not (display-graphic-p))
           (emacs-os-commander--drop-side-window buffer))
          ((and (frame-live-p frame) (eq frame (selected-frame)))
           (emacs-os-commander--drop-hide frame))
          (t (emacs-os-commander--drop-show buffer)))))

(provide 'emacs-os-commander)
;;; emacs-os-commander.el ends here
