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
;; (`wb chat', default http://localhost:8090) with an agent token scoped
;; to one project: this package's own directory, whose CLAUDE.md tells
;; the orchestrator how to answer.  The session working there, in
;; workbench mode, gets each line as a prompt, does the work
;; (usually by driving this Emacs over emacs-os-mcp) and answers with
;; `wb chat reply'.  The answer is printed here, like a command's output.
;;
;; The token comes from auth-source, e.g. a line in ~/.authinfo:
;;
;;   machine localhost port 8090 login emacs-os-commander password wba-...
;;
;; The header line follows the chat's event stream, so it shows the
;; orchestrator coming and going as it happens, and ends with the tmux
;; command that attaches to the orchestrator's session.
;;
;; Lines starting with "/" are the commander's own: /help lists
;; them.  `emacs-os-commander-start-orchestrator' (or /start) launches the
;; orchestrator session in tmux when none is running.
;;
;; Loading this file changes nothing; `emacs-os-commander' opens the buffer,
;; and `emacs-os-commander-buffer' suits `initial-buffer-choice'.

;;; Code:

(require 'auth-source)
(require 'comint)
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
and switching conversations, marking you away and the permission mode.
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

(defcustom emacs-os-commander-transcript-directory "~/"
  "Directory transcripts are saved in when no directory is given.
`/save' and `emacs-os-commander-save-transcript' name the file
emacs-os-commander-YYYY-MM-DD-HHMM.org there."
  :type 'directory)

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

(defface emacs-os-commander-ok
  '((t :inherit success))
  "Face of the listening indicator.")

;;;; State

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

(defvar-local emacs-os-commander--generation 0
  "Counter bumped by `emacs-os-commander-cancel' to drop pending waits.")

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

(defun emacs-os-commander--old-workbench-p (status json)
  "Return t if STATUS and JSON say this Workbench lacks the route.
Workbench answers an unknown route with 404 not_found."
  (and (eql status 404)
       (member (alist-get 'code json) '(nil "not_found"))
       t))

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

(defun emacs-os-commander--error-text (status json)
  "Return a line describing the failed request with STATUS and JSON."
  (let ((code (alist-get 'code json))
        (text (alist-get 'error json)))
    (cond
     ((null status)
      (format "Workbench's chat isn't answering at %s (wb chat on starts it)"
              emacs-os-commander-url))
     ((equal code "no_thread")
      (format "No orchestrator session in %s: /start launches one"
              (abbreviate-file-name emacs-os-commander-directory)))
     ((member code '("bad_token" "token_revoked"))
      (format "The token was refused (%s): wb chat token add %s, then update ~/.authinfo"
              code emacs-os-commander-token-login))
     (text (format "%s (%s)" text status))
     (t (format "HTTP %s" status)))))

;;;; Output

(defun emacs-os-commander--process ()
  "Return the commander's process in the current buffer."
  (get-buffer-process (current-buffer)))

(defun emacs-os-commander--emit (string)
  "Insert STRING as output, followed by a fresh prompt when idle."
  (let ((proc (emacs-os-commander--process)))
    (when proc
      (comint-output-filter
       proc
       (concat string
               (if (> emacs-os-commander--pending 0)
                   ""
                 (propertize emacs-os-commander-prompt
                             'font-lock-face 'emacs-os-commander-prompt)))))))

(defun emacs-os-commander--note (text &optional face)
  "Print TEXT as a one-line note in FACE (default `emacs-os-commander-dim')."
  (emacs-os-commander--emit
   (concat (propertize text 'font-lock-face (or face 'emacs-os-commander-dim))
           "\n")))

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
  "Return reply TEXT laid out for the buffer: marked, indented, styled."
  (let ((lines (split-string (string-trim-right text) "\n"))
        (first t)
        (out nil))
    (dolist (line lines)
      (let ((body (cond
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

(defun emacs-os-commander--print-reply (reply started)
  "Print REPLY, a row from the chat API, for a request sent at STARTED."
  (let ((text (or (alist-get 'text reply) "")))
    (emacs-os-commander--emit
     (concat (emacs-os-commander--render text)
             (propertize (format "  %s · %.0fs\n\n"
                                 (emacs-os-commander--driver-label
                                  (alist-get 'driver reply))
                                 (float-time (time-since started)))
                         'font-lock-face 'emacs-os-commander-dim)))))

;;;; Header line

(defun emacs-os-commander--attach-command ()
  "Return the shell command that attaches to the orchestrator's session."
  (format "tmux attach -t %s" emacs-os-commander-tmux-session))

(defun emacs-os-commander--header ()
  "Return the header line of the commander.
It ends, flush right, with the tmux command that attaches to the
orchestrator: a way in when the chat is not enough."
  (concat
   (propertize " ◆ emacs-os " 'face 'emacs-os-commander-accent)
   (propertize "commander  " 'face 'emacs-os-commander-dim)
   (pcase emacs-os-commander--health
     ('listening
      (concat (propertize "● " 'face 'emacs-os-commander-ok)
              (emacs-os-commander--driver-label
               (alist-get 'driver emacs-os-commander--listener))))
     ('idle (propertize "○ nobody listening" 'face 'warning))
     ('down (propertize "✕ chat down" 'face 'emacs-os-commander-error))
     (_ (propertize "… checking" 'face 'emacs-os-commander-dim)))
   (if (> emacs-os-commander--pending 0)
       (propertize (format "   %s thinking%s"
                           (nth emacs-os-commander--spinner-index
                                emacs-os-commander--spinner-frames)
                           (if (> emacs-os-commander--pending 1)
                               (format " (%d)" emacs-os-commander--pending)
                             ""))
                   'face 'emacs-os-commander-accent)
     "")
   (let ((attach (emacs-os-commander--attach-command)))
     (concat (propertize " " 'display
                         `(space :align-to (- right ,(1+ (string-width attach)))))
             (propertize attach 'face 'emacs-os-commander-dim
                         'help-echo "Attach to the orchestrator's tmux session")))))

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
    (when (and (member type '("state" "patch" "driver")) data)
      (let ((json (ignore-errors
                    (json-parse-string data :object-type 'alist
                                       :array-type 'list :null-object nil
                                       :false-object nil))))
        (with-current-buffer buffer
          (cond ((null json))
                ((equal type "driver")
                 (emacs-os-commander--set-driver-info
                  (or (alist-get 'driver json) json)))
                ((assq 'listener json)
                 (emacs-os-commander--set-listener
                  (alist-get 'listener json)))))))))

(defun emacs-os-commander--set-driver-info (driver)
  "Record DRIVER, the orchestrator's tool, model and effort, and redraw."
  (when emacs-os-commander--listener
    (setf (alist-get 'driver emacs-os-commander--listener) driver)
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
          (emacs-os-commander--stream-event buffer event)))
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

(defun emacs-os-commander--stream-open (buffer)
  "Connect BUFFER's event stream, unless it is connected or gone."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (unless (process-live-p emacs-os-commander--stream)
        (let* ((url (url-generic-parse-url emacs-os-commander-url))
               (token (ignore-errors (emacs-os-commander--token)))
               (proc (and token
                          (ignore-errors
                            (make-network-process
                             :name "emacs-os-commander-stream"
                             :host (url-host url) :service (url-port url)
                             :nowait t :noquery t :coding 'utf-8
                             :filter #'emacs-os-commander--stream-filter
                             :sentinel #'emacs-os-commander--stream-sentinel)))))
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

(defun emacs-os-commander--wait (buffer generation after started &optional answered)
  "Wait for replies in BUFFER to the chat row AFTER, sent at STARTED.
GENERATION drops the wait when `emacs-os-commander-cancel' ran since.
ANSWERED is non-nil once a reply was printed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (= generation emacs-os-commander--generation)
        (emacs-os-commander--request
         "GET"
         (format "/api/v1/wait?after=%s&timeout=%d"
                 (url-hexify-string after) emacs-os-commander-wait-timeout)
         nil
         (lambda (status json)
           (emacs-os-commander--on-wait buffer generation after started answered
                                    status json)))))))

(defun emacs-os-commander--retry (buffer generation after started answered)
  "Call `emacs-os-commander--wait' with these arguments after a pause.
BUFFER, GENERATION, AFTER, STARTED and ANSWERED are passed on."
  (run-at-time emacs-os-commander-retry-delay nil
               #'emacs-os-commander--wait buffer generation after started answered))

(defun emacs-os-commander--on-wait (buffer generation after started answered
                                       status json)
  "Handle a long poll's STATUS and JSON for the row AFTER in BUFFER.
GENERATION, STARTED and ANSWERED are as for `emacs-os-commander--wait'."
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
            (emacs-os-commander--note (emacs-os-commander--error-text status json)
                                  'emacs-os-commander-error)
            (if (memq status '(nil 502 503 504))
                (emacs-os-commander--retry buffer generation after started answered)
              (emacs-os-commander--finish buffer generation)))
           (t
            (setq emacs-os-commander--listener listener
                  emacs-os-commander--health (if listener 'listening 'idle))
            (dolist (reply replies)
              (emacs-os-commander--print-reply reply started))
            (let ((last (alist-get 'id (car (last replies))))
                  (answered (or answered replies)))
              (when (and (alist-get 'waiting_on_user json) (not replies))
                (emacs-os-commander--note
                 "  (waiting on you: a question in the orchestrator's terminal)"))
              (cond
               ((alist-get 'done json)
                (emacs-os-commander--finish buffer generation))
               ((and (null listener) answered)
                ;; Nobody listens, and an answer came: take it as the answer.
                (emacs-os-commander--finish buffer generation))
               ((null listener)
                (emacs-os-commander--retry buffer generation (or last after)
                                       started answered))
               (t
                (emacs-os-commander--wait buffer generation (or last after)
                                      started answered)))))))))))

(defun emacs-os-commander--send (text)
  "Send TEXT to the orchestrator and print its replies when they come."
  (let ((buffer (current-buffer))
        (generation emacs-os-commander--generation)
        (started (current-time))
        (cid (format "cc-%x-%04x" (floor (float-time)) (random 65536))))
    (emacs-os-commander--set-pending 1)
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/send"
         `((text . ,text)
           (repo . ,(expand-file-name emacs-os-commander-directory))
           (cid . ,cid))
         (lambda (status json)
           (when (buffer-live-p buffer)
             (with-current-buffer buffer
               (if (not (eql status 200))
                   (progn
                     (emacs-os-commander--note
                      (emacs-os-commander--error-text status json)
                      'emacs-os-commander-error)
                     (emacs-os-commander--finish buffer generation))
                 (emacs-os-commander--set-listener (alist-get 'listener json))
                 (emacs-os-commander--wait buffer generation
                                       (alist-get 'id (alist-get 'message json))
                                       started))))))
      (error
       (emacs-os-commander--note (error-message-string err) 'emacs-os-commander-error)
       (emacs-os-commander--finish buffer generation)))))

;;;; Model and effort

(defun emacs-os-commander--driver-path ()
  "Return the chat path of this directory's orchestrator driver."
  (concat "/api/v1/driver?repo="
          (url-hexify-string (expand-file-name emacs-os-commander-directory))))

(defun emacs-os-commander--driver-error (status json)
  "Return a line describing a failed driver request with STATUS and JSON."
  (if (emacs-os-commander--old-workbench-p status json)
      "This Workbench cannot set the model or effort yet"
    (emacs-os-commander--error-text status json)))

(defun emacs-os-commander--driver-choices ()
  "Return the chat's answer about the driver: current values and choices.
Signal a `user-error' when the chat cannot give it."
  (pcase-let ((`(,status . ,json)
               (emacs-os-commander--request-now
                (emacs-os-commander--driver-path))))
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

(defun emacs-os-commander--driver-set (buffer status json report)
  "Show in BUFFER the answer STATUS and JSON to a driver change.
REPORT is called with the line to show and non-nil when it failed."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (if (not (eql status 200))
          (funcall report (emacs-os-commander--driver-error status json) t)
        (let ((driver (alist-get 'driver json)))
          (emacs-os-commander--set-driver-info driver)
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
  (let ((buffer (current-buffer)))
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/driver"
         `((repo . ,(expand-file-name emacs-os-commander-directory)) ,@fields)
         (lambda (status json)
           (emacs-os-commander--driver-set buffer status json report)))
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
  (emacs-os-commander--transcript-join
   (mapcan (lambda (item) (emacs-os-commander--transcript-lines item org))
           (emacs-os-commander--transcript-items
            (or end (emacs-os-commander--transcript-end))))))

(defun emacs-os-commander--transcript-source ()
  "Return the commander buffer to take a transcript of, or signal."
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
    ("/save" emacs-os-commander--cmd-save
     "save the conversation (text, or Org for .org); alone, to a dated .org"
     "[FILE]")
    ("/clear" emacs-os-commander--cmd-clear "clear the buffer"))
  "The commander's own commands: (NAME FUNCTION HELP [ARGS]).
FUNCTION is called with the rest of the line, or nil when there is none.
ARGS, when present, is how `/help' shows the arguments.")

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
              " M-p / M-n walk the history.\n"))
     'font-lock-face 'emacs-os-commander-dim))))

(defun emacs-os-commander--cmd-status (&optional _arg)
  "Print whether a driver listens."
  (emacs-os-commander--refresh-health
   (lambda ()
     (emacs-os-commander--note
      (pcase emacs-os-commander--health
        ('listening (format "  listening: %s"
                            (emacs-os-commander--driver-label
                             (alist-get 'driver emacs-os-commander--listener))))
        ('idle "  The chat is up, but no session listens: /start")
        (_ (emacs-os-commander--error-text nil nil)))))))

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

(defun emacs-os-commander--cmd-save (&optional arg)
  "Save the conversation before this line to ARG, or the default file.
Report in the buffer."
  (condition-case err
      (emacs-os-commander--save-transcript
       arg (marker-position comint-last-input-start)
       #'emacs-os-commander--report-note)
    (quit (emacs-os-commander--report-note "Cancelled" nil))
    (error (emacs-os-commander--report-note (error-message-string err) t))))

(defun emacs-os-commander--input-sender (_proc input)
  "Handle INPUT typed at the prompt: a command or a request."
  (let ((text (string-trim input)))
    (cond
     ((string-empty-p text) (emacs-os-commander--emit ""))
     ((string-prefix-p "/" text)
      (let* ((words (split-string text))
             (cmd (assoc (car words) emacs-os-commander--commands))
             (arg (and (cdr words) (string-join (cdr words) " "))))
        (if cmd
            (funcall (nth 1 cmd) arg)
          (emacs-os-commander--note (format "Unknown command %s: /help lists them"
                                        (car (split-string text)))
                                'emacs-os-commander-error))))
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

(defun emacs-os-commander-cancel ()
  "Stop waiting for replies in this buffer; the orchestrator keeps working."
  (interactive)
  (when (emacs-os-commander--stop-waiting)
    (emacs-os-commander--note "  Stopped waiting.  Replies still reach the web app.")))

(defun emacs-os-commander--interrupt-text (status json)
  "Return the note for an interrupt answered with STATUS and JSON."
  (cond
   ((eql status 200)
    (if (alist-get 'stopped json)
        "  Interrupted."
      "  Nothing was running."))
   ;; The interrupt itself answers no_thread, never not_found.
   ((emacs-os-commander--old-workbench-p status json)
    "  This Workbench cannot interrupt yet; it keeps working and replies still reach the web app.")
   (t (concat "  " (emacs-os-commander--error-text status json)))))

(defun emacs-os-commander--interrupted (buffer text &optional failed)
  "Stop waiting in BUFFER and report TEXT, an error when FAILED."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      ;; With nothing pending a prompt is already up: use the echo area.
      (if (emacs-os-commander--stop-waiting)
          (emacs-os-commander--note
           text (and failed 'emacs-os-commander-error))
        (message "%s" (string-trim text))))))

(defun emacs-os-commander-interrupt ()
  "Stop the orchestrator's current turn and stop waiting for its replies.
Workbench's chat ends the turn the orchestrator is running for this
directory; with no turn running it does nothing."
  (interactive)
  (let ((buffer (current-buffer)))
    (condition-case err
        (emacs-os-commander--request
         "POST" "/api/v1/interrupt"
         `((repo . ,(expand-file-name emacs-os-commander-directory)))
         (lambda (status json)
           (emacs-os-commander--interrupted
            buffer (emacs-os-commander--interrupt-text status json)
            (not (eql status 200)))))
      (error
       (emacs-os-commander--interrupted
        buffer (concat "  " (error-message-string err)) t)))))

;;;; The buffer

(defun emacs-os-commander--logo-line (art text)
  "Return a banner line: ART in the accent face, then TEXT."
  (concat "   " (propertize art 'font-lock-face 'emacs-os-commander-accent)
          "   " text "\n"))

(defun emacs-os-commander--insert-banner ()
  "Insert the banner at point."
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
                 'font-lock-face 'emacs-os-commander-dim))))

(defvar-keymap emacs-os-commander-mode-map
  :parent comint-mode-map
  "C-c C-c" #'emacs-os-commander-interrupt
  ;; Escape interrupts only while a reply is pending; otherwise it stays
  ;; the ESC prefix.  Graphical frames only: a terminal sends ESC itself.
  "<escape>" `(menu-item "" emacs-os-commander-interrupt
                         :filter ,(lambda (cmd)
                                    (and (> emacs-os-commander--pending 0) cmd))))

(define-derived-mode emacs-os-commander-mode comint-mode "Commander"
  "Major mode of the emacs-os commander.
Each line goes to the Workbench orchestrator; its replies are printed
like a command's output.  \\[emacs-os-commander-interrupt] stops the orchestrator's
turn, as does Escape while a reply is pending.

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
  "Save the history, stop the spinner and the stream when the buffer goes."
  (emacs-os-commander--stream-close)
  (when emacs-os-commander--spinner-timer
    (cancel-timer emacs-os-commander--spinner-timer))
  (when emacs-os-commander-history-file
    (comint-write-input-ring)))

(defun emacs-os-commander--setup (buffer)
  "Start the commander in BUFFER: its process, banner and prompt."
  (with-current-buffer buffer
    (emacs-os-commander-mode)
    (let ((proc (make-pipe-process :name "emacs-os-commander" :buffer buffer
                                   :noquery t)))
      (emacs-os-commander--insert-banner)
      (set-marker (process-mark proc) (point))
      (emacs-os-commander--emit ""))
    (emacs-os-commander--stream-open buffer)))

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

(provide 'emacs-os-commander)
;;; emacs-os-commander.el ends here
