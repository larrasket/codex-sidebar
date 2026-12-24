;;; codex-sidebar.el --- Project and chat navigation for Codex CLI -*- lexical-binding: t; -*-

;; Author: Florian Margaine
;; Version: 0.3.0
;; Package-Requires: ((emacs "29.1") (projectile "2.8.0"))
;; Keywords: tools, terminals

;;; Commentary:
;; A project/chat sidebar backed by Codex app-server metadata.  Conversations
;; run in Ghostel or vterm buffers.  No transcripts or credentials are copied.
;; Entry point: `codex-sidebar-open'.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)
(require 'seq)
(require 'tab-line)
(require 'projectile)
(declare-function evil-normalize-keymaps "evil-core" (&optional state))
(declare-function evil-set-initial-state "evil-core" (mode state))
(declare-function evil-define-key* "evil-core" (state keymap key def &rest bindings))
(declare-function vterm-mode "vterm")
(declare-function vterm--sentinel "vterm")
(defvar vterm-shell)
(defvar vterm-exit-functions)
(defvar vterm-kill-buffer-on-exit)
(defvar vterm-buffer-name-string)
(defvar vterm-eval-cmds)
(defvar vterm-enable-manipulate-selection-data-by-osc52)
(declare-function ghostel-exec "ghostel" (buffer program &optional args identity))
(declare-function ghostel-send-string "ghostel" (string &optional raw))
(declare-function ghostel-paste-string "ghostel" (string))
(declare-function ghostel-alt-screen-p "ghostel" ())
(declare-function vterm-send-string "vterm" (string &optional paste-p))
(defvar ghostel-kill-buffer-on-exit)
(defvar ghostel-buffer-name-function)
(defvar ghostel-eval-cmds)
(defvar ghostel-enable-osc52)

(defgroup codex-sidebar nil "Codex projects and saved chats." :group 'tools)
(defcustom codex-sidebar-executable "codex" "Codex CLI executable." :type 'string)
(defcustom codex-sidebar-server-arguments '("app-server" "proxy")
  "Arguments for the metadata process.  These never start an inference turn."
  :type '(repeat string))
(defcustom codex-sidebar-terminal-backend 'vterm
  "Terminal to use for newly opened chats.  Live chats keep their backend.
Install the selected package and its native module separately."
  :type '(choice (const :tag "vterm" vterm)
                 (const :tag "Ghostel (libghostty-vt)" ghostel)))
(defcustom codex-sidebar-terminal-hook nil
  "Hook run once in each new terminal after its thread and root are set."
  :type 'hook)
(defcustom codex-sidebar-cli-arguments nil
  "Additional CLI arguments for interactive chats." :type '(repeat string))
(defcustom codex-sidebar-remote-endpoint "unix://"
  "Shared endpoint for terminal chats.  Nil uses the CLI's local resume path."
  :type '(choice (const nil) string))
(defcustom codex-sidebar-width 42 "Sidebar width in columns." :type 'integer)
(defcustom codex-sidebar-history-limit 500 "Maximum recent chats to fetch." :type 'integer)
(defcustom codex-sidebar-recent-count 15 "Chats shown in the Recent section." :type 'integer)
(defcustom codex-sidebar-request-timeout 30 "RPC timeout in seconds." :type 'number)
(defcustom codex-sidebar-state-file (locate-user-emacs-file "codex-sidebar-state.eld")
  "File holding selected/temporary projects and expanded groups, not chat history."
  :type 'file)
(defcustom codex-sidebar-project-open-hook '(codex-sidebar-register-project)
  "Hook run after opening a new, resumed, or already running chat.
Each function receives the chat directory as its only argument.
By default, register its Git repository in Projectile's known projects."
  :type 'hook)

(defface codex-sidebar-project-face '((t :inherit font-lock-keyword-face :weight bold))
  "Project heading face.")
(defface codex-sidebar-live-face '((t :inherit success)) "Live terminal indicator.")

(defvar codex-sidebar--process nil)
(defvar codex-sidebar--ready nil)
(defvar codex-sidebar--pending (make-hash-table :test #'eql))
(defvar codex-sidebar--queue nil)
(defvar codex-sidebar--sequence 0)
(defvar codex-sidebar--threads nil)
(defvar codex-sidebar--drafts nil)
(defvar codex-sidebar--starting nil)
(defvar codex-sidebar--terminals (make-hash-table :test #'equal))
(defvar codex-sidebar--projects nil)
(defvar codex-sidebar--selected nil)
(defvar codex-sidebar--expanded nil)
(defvar codex-sidebar--state-loaded nil)
(defvar codex-sidebar--generation 0)
(defvar codex-sidebar--status "Not connected")
(defvar codex-sidebar--refreshing nil)
(defvar codex-sidebar--refresh-timer nil)
(defvar codex-sidebar--render-timer nil)
(defvar codex-sidebar--last-refresh 0)
(defvar-local codex-sidebar-thread-id nil)
(defvar-local codex-sidebar-project-root nil)

(defun codex-sidebar--get (object key)
  "Read KEY from a JSON OBJECT."
  (and (hash-table-p object) (gethash key object)))

(defvar codex-sidebar--directory-cache nil
  "Directory cache bound for the duration of a sidebar render.")

(defun codex-sidebar--directory (directory)
  "Return a canonical local DIRECTORY, including a trailing slash."
  (when (file-remote-p directory) (user-error "Codex sidebar currently supports local directories"))
  (or (and codex-sidebar--directory-cache
           (gethash directory codex-sidebar--directory-cache))
      (let ((root (file-name-as-directory (file-truename (expand-file-name directory)))))
        (when codex-sidebar--directory-cache
          (puthash directory root codex-sidebar--directory-cache)
          (puthash root root codex-sidebar--directory-cache))
        root)))

(defun codex-sidebar--context ()
  "Return the current Projectile project, or a temporary directory project."
  (if (and (derived-mode-p 'codex-sidebar-mode) codex-sidebar--selected)
      (cl-find codex-sidebar--selected codex-sidebar--projects :key (lambda (p) (plist-get p :root)) :test #'equal)
    (let* ((root (ignore-errors
                   ;; Explicit navigation should notice newly initialized repos,
                   ;; even if Projectile cached a negative lookup earlier.
                   (let ((projectile-project-root-cache (make-hash-table :test #'equal)))
                     (projectile-project-root))))
           (directory (codex-sidebar--directory (or root default-directory))))
      (list :root directory :name (file-name-nondirectory (directory-file-name directory))
            :temporary (not root)))))

(defun codex-sidebar--load-state ()
  (unless codex-sidebar--state-loaded
    (setq codex-sidebar--state-loaded t)
    (when (file-readable-p codex-sidebar-state-file)
      (condition-case err
          (let ((state (with-temp-buffer
                         (insert-file-contents codex-sidebar-state-file)
                         (read (current-buffer)))))
            (when (eq (plist-get state :version) 1)
              (setq codex-sidebar--projects
                    (cl-remove-if-not
                     (lambda (p) (and (stringp (plist-get p :root))
                                      (file-name-absolute-p (plist-get p :root))
                                      (stringp (plist-get p :name))))
                     (plist-get state :projects))
                    codex-sidebar--expanded (cl-remove-if-not #'stringp (plist-get state :expanded)))))
        (error (display-warning 'codex-sidebar (error-message-string err)))))))

(defun codex-sidebar--save-state ()
  (make-directory (file-name-directory codex-sidebar-state-file) t)
  (let ((temporary (make-temp-file (concat codex-sidebar-state-file "."))))
    (unwind-protect
        (progn
          (with-temp-file temporary
            (let ((print-length nil) (print-level nil))
              (prin1 (list :version 1 :projects codex-sidebar--projects
                           :expanded codex-sidebar--expanded) (current-buffer))))
          (set-file-modes temporary #o600)
          (rename-file temporary codex-sidebar-state-file t))
      (when (file-exists-p temporary) (delete-file temporary)))))

(defun codex-sidebar--remember (project)
  (setq codex-sidebar--projects
        (cons project (cl-remove (plist-get project :root) codex-sidebar--projects
                                :key (lambda (p) (plist-get p :root)) :test #'equal)))
  (codex-sidebar--save-state))

(defun codex-sidebar--error (message-text)
  (setq codex-sidebar--status message-text codex-sidebar--refreshing nil)
  (codex-sidebar--render)
  (message "Codex: %s" message-text))

(defun codex-sidebar--send (message-object)
  (let ((text (json-serialize message-object :null-object nil :false-object :false)))
    (if (process-get codex-sidebar--process 'websocket)
        (codex-sidebar--ws-send codex-sidebar--process 1 (encode-coding-string text 'utf-8))
      (process-send-string codex-sidebar--process (concat text "\n")))))

(defun codex-sidebar--bytes (number count)
  (apply #'unibyte-string
         (cl-loop for shift from (* 8 (1- count)) downto 0 by 8
                  collect (logand 255 (ash number (- shift))))))

(defun codex-sidebar--ws-send (process opcode payload)
  "Send a masked WebSocket PAYLOAD through the local Codex proxy PROCESS."
  (let* ((size (length payload))
         (mask (apply #'unibyte-string (cl-loop repeat 4 collect (random 256))))
         (masked (copy-sequence payload)))
    (dotimes (i size) (aset masked i (logxor (aref payload i) (aref mask (% i 4)))))
    (process-send-string
     process (concat (unibyte-string (logior 128 opcode))
                     (cond ((< size 126) (unibyte-string (logior 128 size)))
                           ((< size 65536) (concat (unibyte-string 254) (codex-sidebar--bytes size 2)))
                           (t (concat (unibyte-string 255) (codex-sidebar--bytes size 8))))
                     mask masked))))

(defun codex-sidebar--wire-filter (process chunk)
  "Handle JSONL or WebSocket framing without blocking on incomplete input."
  (if (not (process-get process 'websocket))
      (codex-sidebar--filter process chunk)
    (condition-case err
        (let ((data (concat (or (process-get process 'wire-input) "") chunk)))
          (unless (process-get process 'upgraded)
            (when-let* ((end (string-match "\r\n\r\n" data)))
              (let* ((headers (substring data 0 end))
                     (accept (base64-encode-string
                              (secure-hash 'sha1 (concat (process-get process 'ws-key)
                                                       "258EAFA5-E914-47DA-95CA-C5AB0DC85B11") nil nil t) t)))
                (unless (and (string-match-p "\\`HTTP/1.[01] 101" headers)
                             (let ((case-fold-search t))
                               (string-match-p (concat "Sec-WebSocket-Accept: *" (regexp-quote accept)) headers)))
                  (error "Codex WebSocket upgrade failed: %s" (car (split-string headers "\r\n"))))
                (setq data (substring data (+ end 4)))
                (process-put process 'upgraded t)
                (when-let* ((timer (process-get process 'upgrade-timer))) (cancel-timer timer))
                (codex-sidebar--initialize))))
          (when (process-get process 'upgraded)
            (let ((continue t))
              (while (and continue (>= (length data) 2))
                (let* ((first (aref data 0)) (second (aref data 1))
                       (opcode (logand first 15)) (length-code (logand second 127))
                       (header-size (cond ((= length-code 126) 4) ((= length-code 127) 10) (t 2))))
                  (when (or (/= 0 (logand first 112)) (/= 0 (logand second 128)))
                    (error "Unsupported Codex WebSocket frame"))
                  (if (< (length data) header-size)
                      (setq continue nil)
                    (let ((size (if (< length-code 126) length-code
                                  (let ((n 0))
                                    (cl-loop for i from 2 below header-size
                                             do (setq n (+ (ash n 8) (aref data i)))) n))))
                      (when (> size (* 8 1024 1024)) (error "Codex metadata frame exceeds 8 MiB"))
                      (if (< (length data) (+ header-size size))
                          (setq continue nil)
                        (let ((payload (substring data header-size (+ header-size size))))
                          (setq data (substring data (+ header-size size)))
                          (pcase opcode
                            (8 (delete-process process) (setq continue nil))
                            (9 (codex-sidebar--ws-send process 10 payload))
                            (10 nil)
                            ((or 0 1)
                             (when (= opcode 0)
                               (unless (process-get process 'fragment) (error "Unexpected WebSocket continuation"))
                               (setq payload (concat (process-get process 'fragment) payload)))
                             (if (= 0 (logand first 128))
                                 (process-put process 'fragment payload)
                               (process-put process 'fragment nil)
                               (codex-sidebar--dispatch
                                (json-parse-string (decode-coding-string payload 'utf-8)
                                                   :object-type 'hash-table :array-type 'list
                                                   :null-object nil :false-object :false))))
                            (_ (error "Unsupported WebSocket opcode %s" opcode)))))))))))
          (process-put process 'wire-input data))
      (error
       (codex-sidebar--error (error-message-string err))
       (when (process-live-p process) (delete-process process))))))

(defun codex-sidebar--rpc-now (method params success failure)
  (let* ((id (cl-incf codex-sidebar--sequence))
         (timer (run-at-time
                 codex-sidebar-request-timeout nil
                 (lambda ()
                   (when-let* ((pending (gethash id codex-sidebar--pending)))
                     (remhash id codex-sidebar--pending)
                     (funcall (nth 1 pending) (format "%s timed out; refresh to retry" method)))))))
    (puthash id (list success failure timer) codex-sidebar--pending)
    (codex-sidebar--send `((id . ,id) (method . ,method) (params . ,params)))))

(defun codex-sidebar--dispatch (message-object)
  (let ((id (codex-sidebar--get message-object "id")))
    (cond
     (id
      (when-let* ((pending (gethash id codex-sidebar--pending)))
        (remhash id codex-sidebar--pending)
        (cancel-timer (nth 2 pending))
        (if-let* ((failure (codex-sidebar--get message-object "error")))
            (funcall (nth 1 pending) (or (codex-sidebar--get failure "message") "RPC error"))
          (funcall (car pending) (codex-sidebar--get message-object "result")))))
     ((member (codex-sidebar--get message-object "method")
              '("thread/started" "thread/archived" "thread/name/updated"))
      (when (equal (codex-sidebar--get message-object "method") "thread/started")
        (codex-sidebar--adopt-thread
         (codex-sidebar--get (codex-sidebar--get message-object "params") "thread")))
      (codex-sidebar--schedule-refresh)))))

(defun codex-sidebar--adopt-thread (thread)
  "Associate a fresh CLI terminal with its server-issued THREAD identifier."
  (let* ((root (codex-sidebar--thread-root thread))
         (draft (cl-find-if
                 (lambda (d)
                   (and (string-prefix-p "pending:" (gethash "id" d))
                        (equal root (codex-sidebar--thread-root d))))
                 codex-sidebar--drafts)))
    (when draft
      (let* ((old-id (gethash "id" draft)) (id (gethash "id" thread))
             (buffer (gethash old-id codex-sidebar--terminals)))
        (maphash (lambda (key value) (puthash key value draft)) thread)
        (remhash old-id codex-sidebar--terminals)
        (when (buffer-live-p buffer)
          (puthash id buffer codex-sidebar--terminals)
          (with-current-buffer buffer
            (setq codex-sidebar-thread-id id)
            (rename-buffer (format "*codex %s %s*"
                                   (file-name-nondirectory (directory-file-name root))
                                   (substring id 0 (min 8 (length id)))) t)))
        (setq codex-sidebar--starting (delete root codex-sidebar--starting))
        (codex-sidebar--render)))))

(defun codex-sidebar--filter (process text)
  "Decode complete JSON lines from PROCESS, preserving partial chunks in TEXT."
  (let* ((data (concat (or (process-get process 'partial) "") text))
         (start 0))
    (while (string-match "\n" data start)
      (let ((line (substring data start (match-beginning 0))))
        (setq start (match-end 0))
        (unless (string-empty-p line)
          (condition-case err
              (codex-sidebar--dispatch
               (json-parse-string line :object-type 'hash-table :array-type 'list
                                  :null-object nil :false-object :false))
            (error (codex-sidebar--error (error-message-string err)))))))
    (process-put process 'partial (substring data start))))

(defun codex-sidebar--sentinel (process event)
  (when-let* ((timer (process-get process 'upgrade-timer))) (cancel-timer timer))
  (when (and (eq process codex-sidebar--process) (not (process-live-p process)))
    (setq codex-sidebar--ready nil codex-sidebar--process nil)
    (let ((pending codex-sidebar--pending) (queue codex-sidebar--queue))
      (setq codex-sidebar--pending (make-hash-table :test #'eql) codex-sidebar--queue nil)
      (maphash (lambda (_id request)
                 (cancel-timer (nth 2 request))
                 (funcall (nth 1 request) (concat "Metadata server stopped: " (string-trim event))))
               pending)
      (dolist (request queue) (funcall (nth 3 request) "Metadata server stopped; refresh to reconnect")))))

(defun codex-sidebar--connect ()
  (unless (process-live-p codex-sidebar--process)
    (unless (executable-find codex-sidebar-executable)
      (user-error "Cannot find %s" codex-sidebar-executable))
    (setq codex-sidebar--ready nil)
    (let ((default-directory (expand-file-name "~/")))
      (setq codex-sidebar--process
            (make-process :name "codex-sidebar-server" :buffer nil
                          :stderr (get-buffer-create "*Codex sidebar server log*")
                          :command
                          (if (equal codex-sidebar-server-arguments '("app-server" "proxy"))
                              (list "/bin/sh" "-c"
                                    (format "%s app-server daemon start >&2 && exec %s app-server proxy"
                                            (shell-quote-argument codex-sidebar-executable)
                                            (shell-quote-argument codex-sidebar-executable)))
                            (cons codex-sidebar-executable codex-sidebar-server-arguments))
                          :coding (if (member "proxy" codex-sidebar-server-arguments) 'binary 'utf-8-unix)
                          :connection-type 'pipe :noquery t
                          :filter #'codex-sidebar--wire-filter :sentinel #'codex-sidebar--sentinel)))
    (if (not (member "proxy" codex-sidebar-server-arguments))
        (codex-sidebar--initialize)
      (process-put codex-sidebar--process 'websocket t)
      (let ((key (base64-encode-string
                  (apply #'unibyte-string (cl-loop repeat 16 collect (random 256))) t))
            (process codex-sidebar--process))
        (process-put process 'ws-key key)
        (process-put process 'upgrade-timer
                     (run-at-time codex-sidebar-request-timeout nil
                                  (lambda ()
                                    (unless (process-get process 'upgraded)
                                      (codex-sidebar--error "Codex WebSocket handshake timed out")
                                      (when (process-live-p process) (delete-process process))))))
        (process-send-string process
                             (concat "GET / HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                                     "Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                                     "Sec-WebSocket-Key: " key "\r\n\r\n"))))))

(defun codex-sidebar--initialize ()
    (codex-sidebar--rpc-now
     "initialize" '((clientInfo . ((name . "codex_sidebar")
                                   (title . "Emacs Codex Sidebar") (version . "0.2.0"))))
     (lambda (_result)
       (codex-sidebar--send '((method . "initialized")))
       (setq codex-sidebar--ready t)
       (let ((queue codex-sidebar--queue))
         (setq codex-sidebar--queue nil)
         (dolist (request queue) (apply #'codex-sidebar--rpc-now request))))
     (lambda (error-text)
       (when (process-live-p codex-sidebar--process) (delete-process codex-sidebar--process))
       (codex-sidebar--error error-text))))

(defun codex-sidebar--request (method params success &optional failure)
  "Send an asynchronous metadata request; never block Emacs waiting for a reply."
  (let ((request (list method params success (or failure #'codex-sidebar--error))))
    (if (and codex-sidebar--ready (process-live-p codex-sidebar--process))
        (apply #'codex-sidebar--rpc-now request)
      (setq codex-sidebar--queue (append codex-sidebar--queue (list request)))
      (condition-case err
          (codex-sidebar--connect)
        ((error quit)
         ;; A synchronous startup failure has no sentinel to drain the queue.
         (setq codex-sidebar--queue (delq request codex-sidebar--queue))
         (funcall (nth 3 request) (error-message-string err))
         (signal (car err) (cdr err)))))))

(defun codex-sidebar-refresh (&optional on-ready)
  "Refresh saved chats, then call ON-READY on success.
Keep the current view on error."
  (interactive)
  (setq codex-sidebar--refreshing t codex-sidebar--status "Loading history…"
        codex-sidebar--last-refresh (float-time))
  (let ((generation (cl-incf codex-sidebar--generation)))
    (codex-sidebar--fetch-page generation nil nil on-ready)))

(defun codex-sidebar--fetch-page (generation cursor accumulated &optional on-ready)
  (codex-sidebar--request
   "thread/list"
   `((limit . ,(min 100 (max 1 (- codex-sidebar-history-limit (length accumulated)))))
     (sortKey . "updated_at") (cursor . ,cursor)
     (sourceKinds . ["cli" "vscode" "appServer" "unknown"])
     (modelProviders . []) (useStateDbOnly . t))
   (lambda (result)
     (when (= generation codex-sidebar--generation)
       (let ((threads (append accumulated (codex-sidebar--get result "data")))
             (next (codex-sidebar--get result "nextCursor")))
         (if (and next (< (length threads) codex-sidebar-history-limit))
             (codex-sidebar--fetch-page generation next threads on-ready)
           ;; Codex indexes a new chat only after its first user message.  Keep
           ;; empty tabs visible only while their terminal is still open.
           (setq codex-sidebar--drafts
                 (cl-remove-if
                  (lambda (draft)
                    (let ((id (codex-sidebar--get draft "id")))
                      (or (cl-find id threads
                                   :key (lambda (thread) (codex-sidebar--get thread "id")) :test #'equal)
                          (not (or (codex-sidebar--live-buffer id)
                                   (and (string-prefix-p "pending:" id)
                                        (member (codex-sidebar--thread-root draft) codex-sidebar--starting)))))))
                  codex-sidebar--drafts))
           (setq codex-sidebar--threads (append codex-sidebar--drafts threads) codex-sidebar--refreshing nil
                 codex-sidebar--status (format "%d chats%s" (length threads) (if next " (history limit reached)" "")))
           (codex-sidebar--schedule-render)
           (when on-ready (funcall on-ready))))))
   (lambda (error-text)
     (when (= generation codex-sidebar--generation) (codex-sidebar--error error-text)))))

(defun codex-sidebar--schedule-render ()
  "Apply history updates after navigation has been idle for a moment."
  (when (and (get-buffer "*Codex*") (not (timerp codex-sidebar--render-timer)))
    (setq codex-sidebar--render-timer
          (run-with-idle-timer .3 nil
           (lambda ()
             (setq codex-sidebar--render-timer nil)
             (codex-sidebar--render))))))

(defun codex-sidebar--schedule-refresh ()
  (unless (timerp codex-sidebar--refresh-timer)
    (setq codex-sidebar--refresh-timer
          (run-with-idle-timer .3 nil
           (lambda ()
             (setq codex-sidebar--refresh-timer nil)
             (when (and (get-buffer "*Codex*") (not codex-sidebar--refreshing))
               (codex-sidebar-refresh)))))))

(defun codex-sidebar--focus-refresh (_frame)
  (when (and (derived-mode-p 'codex-sidebar-mode) (not codex-sidebar--refreshing)
             (> (- (float-time) codex-sidebar--last-refresh) 2))
    (codex-sidebar--schedule-refresh)))

(defun codex-sidebar--thread-root (thread)
  (when-let* ((cwd (codex-sidebar--get thread "cwd")))
    (condition-case nil (codex-sidebar--directory cwd) (error cwd))))

(defun codex-sidebar--title (thread)
  (let ((title (or (codex-sidebar--get thread "name") (codex-sidebar--get thread "preview"))))
    (if (and (stringp title) (not (string-empty-p (string-trim title))))
        (replace-regexp-in-string "[\n\r\t ]+" " " (string-trim title))
      "New chat")))

(defun codex-sidebar--live-buffer (id)
  (let ((buffer (gethash id codex-sidebar--terminals)))
    (and (buffer-live-p buffer) (process-live-p (get-buffer-process buffer)) buffer)))

(defun codex-sidebar--row (text entry &optional face)
  (insert (propertize (concat text "\n") 'codex-sidebar-entry entry
                      'mouse-face 'highlight 'face face
                      'help-echo (or (plist-get entry :root) text))))

(defun codex-sidebar--thread-row (thread &optional indent)
  (let* ((id (codex-sidebar--get thread "id")) (live (codex-sidebar--live-buffer id))
         (title (codex-sidebar--title thread)))
    (codex-sidebar--row
     (format "%s%s %s" (or indent "  ") (if live "●" "·") title)
     (list :kind 'thread :id id :thread thread :root (codex-sidebar--thread-root thread))
     (and live 'codex-sidebar-live-face))))

(defun codex-sidebar--all-projects ()
  (let ((projects (copy-sequence codex-sidebar--projects)))
    (dolist (root (delete-dups (append projectile-known-projects
                                     (mapcar #'codex-sidebar--thread-root codex-sidebar--threads))))
      (when (and (stringp root) (not (file-remote-p root)) (file-directory-p root))
        (let ((directory (codex-sidebar--directory root)))
          (unless (cl-find directory projects :key (lambda (p) (plist-get p :root)) :test #'equal)
            (push (list :root directory :name (file-name-nondirectory (directory-file-name directory))) projects)))))
    (sort projects (lambda (a b)
                     (if (equal (plist-get a :root) codex-sidebar--selected) t
                       (and (not (equal (plist-get b :root) codex-sidebar--selected))
                            (string-lessp (plist-get a :root) (plist-get b :root))))))))

(defun codex-sidebar--entry () (get-text-property (line-beginning-position) 'codex-sidebar-entry))
(defun codex-sidebar--entry-key (entry)
  (cons (plist-get entry :kind) (or (plist-get entry :id) (plist-get entry :root))))

(defun codex-sidebar--project-rows (project)
  (let* ((root (plist-get project :root))
         (expanded (member root codex-sidebar--expanded))
         (selected (equal root codex-sidebar--selected)))
    (codex-sidebar--row
     (format "%s %s%s%s" (if expanded "▾" "▸") (if selected "▶ " "")
             (plist-get project :name) (if (plist-get project :temporary) " [temporary]" ""))
     (list :kind 'project :root root :project project) 'codex-sidebar-project-face)
    (when expanded
      (codex-sidebar--row "    + New chat" (list :kind 'new :root root))
      (dolist (thread codex-sidebar--threads)
        (when (equal root (codex-sidebar--thread-root thread))
          (codex-sidebar--thread-row thread "    "))))))

(defun codex-sidebar--render ()
  (when-let* ((buffer (get-buffer "*Codex*")))
    (with-current-buffer buffer
      (let* ((inhibit-read-only t)
             (codex-sidebar--directory-cache (make-hash-table :test #'equal))
             (projects (codex-sidebar--all-projects))
             (old-entry (codex-sidebar--entry))
             (old-key (and old-entry (codex-sidebar--entry-key old-entry)))
             (old-line (line-number-at-pos))
             (old-column (current-column))
             (windows (mapcar (lambda (window)
                                (cons window (- (line-number-at-pos (window-start window))
                                                old-line)))
                              (get-buffer-window-list buffer nil t)))
             (position nil)
             (distance nil))
        (erase-buffer)
        (insert (propertize "Codex\n" 'face 'bold)
                (propertize (concat codex-sidebar--status "\n\n") 'face 'shadow))
        (insert (propertize "Current project\n" 'face 'bold))
        (dolist (project projects)
          (when (equal (plist-get project :root) codex-sidebar--selected)
            (codex-sidebar--project-rows project)))
        (insert (propertize "\nRecent chats\n" 'face 'bold))
        (dolist (thread (seq-take codex-sidebar--threads codex-sidebar-recent-count))
          (codex-sidebar--thread-row thread))
        (insert (propertize "\nProjects\n" 'face 'bold))
        (dolist (project projects)
          (unless (equal (plist-get project :root) codex-sidebar--selected)
            (codex-sidebar--project-rows project)))
        (insert (propertize
                 (concat "\nn new  RET open  TAB fold\n"
                         (if (bound-and-true-p evil-local-mode)
                             "j/k move  h/l fold/open  gg/G jump\ngr"
                           "g")
                         " refresh  / search  p project\nr rename  a archive  q hide\n")
                 'face 'shadow))
        (goto-char (point-min))
        (while (not (eobp))
          ;; A chat can occur in both Recent chats and an expanded project.
          ;; Restore the closest occurrence instead of always the first one.
          (when (and old-key
                     (equal old-key (codex-sidebar--entry-key (codex-sidebar--entry))))
            (let ((candidate-distance (abs (- (line-number-at-pos) old-line))))
              (when (or (null distance) (< candidate-distance distance))
                (setq position (point) distance candidate-distance))))
          (forward-line 1))
        (goto-char (point-min))
        (if position (goto-char position) (forward-line (1- old-line)))
        (move-to-column old-column)
        (dolist (saved windows)
          (let ((start (save-excursion
                         (forward-line (cdr saved))
                         (line-beginning-position))))
            (set-window-start (car saved) start t)))))))

(defun codex-sidebar--show ()
  (let ((buffer (get-buffer-create "*Codex*")))
    (with-current-buffer buffer (unless (derived-mode-p 'codex-sidebar-mode) (codex-sidebar-mode)))
    (select-window
     (display-buffer-in-side-window buffer `((side . left) (slot . 0) (window-width . ,codex-sidebar-width))))
    (set-window-dedicated-p (selected-window) t)
    (codex-sidebar--render)))

(defun codex-sidebar--goto-row (kind key value)
  "Select the first KIND row with KEY equal to VALUE, returning its position."
  (let ((pos (save-excursion
               (goto-char (point-min))
               (catch 'found
                 (while (not (eobp))
                   (let ((entry (codex-sidebar--entry)))
                     (when (and (eq kind (plist-get entry :kind))
                                (equal value (plist-get entry key)))
                       (throw 'found (point))))
                   (forward-line 1))))))
    (when pos (goto-char pos))))

(defun codex-sidebar-next-entry (count)
  "Move COUNT actionable rows forward, skipping headings and help."
  (interactive "p")
  (let ((step (if (< count 0) -1 1))
        (left (abs count))
        (target (point)))
    (while (and (> left 0) (= (forward-line step) 0))
      (when (codex-sidebar--entry)
        (setq target (point))
        (cl-decf left)))
    (goto-char target)))

(defun codex-sidebar-previous-entry (count)
  "Move COUNT actionable rows backward."
  (interactive "p")
  (codex-sidebar-next-entry (- count)))

(defun codex-sidebar-first-entry ()
  "Jump to the first selectable row."
  (interactive)
  (goto-char (point-min))
  (codex-sidebar-next-entry 1))

(defun codex-sidebar-last-entry ()
  "Jump to the last selectable row."
  (interactive)
  (goto-char (point-max))
  (codex-sidebar-previous-entry 1))

(defun codex-sidebar-parent ()
  "Go to the chat's project, or collapse an expanded project."
  (interactive)
  (let* ((entry (codex-sidebar--entry))
         (root (plist-get entry :root)))
    (if (eq (plist-get entry :kind) 'project)
        (when (member root codex-sidebar--expanded) (codex-sidebar-toggle-project))
      (when root (codex-sidebar--goto-row 'project :root root)))))

(defun codex-sidebar-expand-or-open ()
  "Expand a project, enter its first row, or activate a chat."
  (interactive)
  (let ((entry (codex-sidebar--entry)))
    (if (eq (plist-get entry :kind) 'project)
        (if (member (plist-get entry :root) codex-sidebar--expanded)
            (codex-sidebar-next-entry 1)
          (codex-sidebar-toggle-project))
      (codex-sidebar-activate))))

;;;###autoload
(defun codex-sidebar-toggle ()
  "Focus the sidebar from a chat or editor.  Hide it when already focused."
  (interactive)
  (if (derived-mode-p 'codex-sidebar-mode)
      (quit-window)
    (codex-sidebar-open)))

;;;###autoload
(defun codex-sidebar-open ()
  "Open the chat sidebar with the current Projectile project selected.
Outside a Projectile project, use the current directory as a temporary project."
  (interactive)
  (let ((thread-id codex-sidebar-thread-id)
        (project (if codex-sidebar-project-root
                     (list :root codex-sidebar-project-root
                           :name (file-name-nondirectory
                                  (directory-file-name codex-sidebar-project-root)))
                   (codex-sidebar--context))))
    (codex-sidebar--load-state)
    (codex-sidebar--remember project)
    (setq codex-sidebar--selected (plist-get project :root))
    (cl-pushnew codex-sidebar--selected codex-sidebar--expanded :test #'equal)
    (codex-sidebar--show)
    (codex-sidebar-refresh)
    (or (and thread-id (codex-sidebar--goto-row 'thread :id thread-id))
        (codex-sidebar--goto-row 'project :root codex-sidebar--selected)))
  (add-hook 'window-selection-change-functions #'codex-sidebar--focus-refresh))

(defun codex-sidebar-select-project ()
  "Select a known Projectile project or a temporary directory."
  (interactive)
  (let* ((roots (delete-dups (append projectile-known-projects
                                    (mapcar (lambda (p) (plist-get p :root)) (codex-sidebar--all-projects)))))
         (root (completing-read "Project directory (or enter another directory): " roots nil nil))
         (default-directory (codex-sidebar--directory root)))
    (unless (file-directory-p default-directory) (user-error "Directory does not exist"))
    (with-temp-buffer (setq default-directory (codex-sidebar--directory root)) (codex-sidebar-open))))

(defun codex-sidebar-activate ()
  "Open the chat or select the project on the current line."
  (interactive)
  (let ((entry (codex-sidebar--entry)))
    (pcase (plist-get entry :kind)
      ('thread (codex-sidebar--open-thread (plist-get entry :thread)))
      ('new (codex-sidebar-new-chat (plist-get entry :root)))
      ('project
       (setq codex-sidebar--selected (plist-get entry :root))
       (cl-pushnew codex-sidebar--selected codex-sidebar--expanded :test #'equal)
       (codex-sidebar--remember (plist-get entry :project)) (codex-sidebar--render)))))

(defun codex-sidebar-toggle-project ()
  "Expand or collapse the project on the current line."
  (interactive)
  (let* ((entry (codex-sidebar--entry)) (root (plist-get entry :root)))
    (when (eq (plist-get entry :kind) 'project)
      (if (member root codex-sidebar--expanded)
          (setq codex-sidebar--expanded (delete root codex-sidebar--expanded))
        (push root codex-sidebar--expanded))
      (codex-sidebar--save-state) (codex-sidebar--render))))

;;; Chat tabs

(defvar codex-sidebar--tab-counter 0)
(defvar-local codex-sidebar--tab-order nil)
(defvar-local codex-sidebar--old-tab-line nil)

(defun codex-sidebar--chat-buffers ()
  "List live chats in opening order, even after draft IDs change."
  (let (buffers)
    (maphash (lambda (id buffer)
               (when (and (codex-sidebar--live-buffer id)
                          (buffer-local-value 'codex-sidebar--tab-order buffer))
                 (push buffer buffers)))
             codex-sidebar--terminals)
    (sort buffers (lambda (a b)
                    (< (buffer-local-value 'codex-sidebar--tab-order a)
                       (buffer-local-value 'codex-sidebar--tab-order b))))))

(defun codex-sidebar--tabs ()
  "Return clickable tabs for live Codex sessions in this window."
  (cl-loop for buffer in (codex-sidebar--chat-buffers)
           for n from 1
           for id = (buffer-local-value 'codex-sidebar-thread-id buffer)
           for thread = (cl-find id codex-sidebar--threads :test #'equal
                                 :key (lambda (item) (gethash "id" item)))
           for title = (codex-sidebar--title thread)
           for selected = (eq buffer (current-buffer))
           for root = (buffer-local-value 'codex-sidebar-project-root buffer)
           collect `((buffer . ,buffer)
                     (selected . ,selected)
                     (hint . ,(concat title "\n" (or root "")))
                     (name . ,(format " %s%d  %s " (if selected "▸ " "  ") n
                                      (truncate-string-to-width title 25 nil nil "…"))))))

(defun codex-sidebar--format-tab (tab tabs)
  "Show the full chat title and project on hover over TAB in TABS."
  (propertize (tab-line-tab-name-format-default tab tabs)
              'help-echo (alist-get 'hint tab)))

(defun codex-sidebar--format-tabs ()
  "Use Emacs tab rendering without adding global workspace tabs."
  (let ((tab-line-new-button-show nil)
        (tab-line-close-button-show nil)
        (tab-line-tab-name-format-function #'codex-sidebar--format-tab)
        (tab-line-tab-face-functions nil))
    (tab-line-format)))

(defun codex-sidebar-next-tab (&optional count)
  "Select the chat COUNT tabs ahead in this window, wrapping at the end."
  (interactive "p")
  (let* ((tabs (codex-sidebar--chat-buffers))
         (pos (cl-position (current-buffer) tabs)))
    (when pos
      (codex-sidebar-select-tab (1+ (mod (+ pos (or count 1)) (length tabs)))))))

(defun codex-sidebar-previous-tab (&optional count)
  "Select the chat COUNT tabs back in this window."
  (interactive "p")
  (codex-sidebar-next-tab (- (or count 1))))

(defun codex-sidebar-select-tab (number)
  "Select the open chat numbered NUMBER in the current window."
  (interactive (list (if (and (integerp last-command-event)
                              (<= ?1 last-command-event ?9))
                         (- last-command-event ?0)
                       (read-number "Chat tab: "))))
  (let ((buffer (and (integerp number) (> number 0)
                     (nth (1- number) (codex-sidebar--chat-buffers))))
        (switch-to-buffer-obey-display-actions nil))
    (unless buffer (user-error "No chat tab %s" number))
    (switch-to-buffer buffer)))

;;; Terminal input

(defun codex-sidebar--terminal-input (text &optional paste)
  "Send TEXT to this Codex terminal, using bracketed paste for PASTE."
  (unless (and codex-sidebar-thread-id
               (eq (current-buffer) (codex-sidebar--live-buffer codex-sidebar-thread-id)))
    (user-error "Select a running Codex chat"))
  (cond
   ((derived-mode-p 'ghostel-mode)
    (if paste (ghostel-paste-string text) (ghostel-send-string text t)))
   ((derived-mode-p 'vterm-mode)
    (if paste (vterm-send-string text t)
      (process-send-string (get-buffer-process (current-buffer)) text)))
   (t (user-error "Unsupported Codex terminal"))))

(defun codex-sidebar--scroll (lines)
  "Move toward newer messages by LINES, or older ones if negative."
  (if (or (member "--no-alt-screen" codex-sidebar-cli-arguments)
          (and (derived-mode-p 'ghostel-mode) (not (ghostel-alt-screen-p))))
      (scroll-up lines)
    ;; The full-screen TUI owns history.  Send SGR wheel events near the
    ;; top of the transcript, away from the editable composer.
    (let ((event (if (< lines 0) "\e[<64;2;2M" "\e[<65;2;2M")))
      (codex-sidebar--terminal-input
       (apply #'concat (make-list (min 1000 (abs lines)) event))))))

(defun codex-sidebar-scroll-line-up (count)
  "Scroll toward older messages by COUNT lines."
  (interactive "p")
  (codex-sidebar--scroll (- count)))

(defun codex-sidebar-scroll-line-down (count)
  "Scroll toward newer messages by COUNT lines."
  (interactive "p")
  (codex-sidebar--scroll count))

(defun codex-sidebar-scroll-up (&optional count)
  "Scroll half a window toward older messages, or COUNT lines."
  (interactive "P")
  (codex-sidebar--scroll (- (if count (prefix-numeric-value count)
                             (max 1 (/ (window-body-height) 2))))))

(defun codex-sidebar-scroll-down (&optional count)
  "Scroll half a window toward newer messages, or COUNT lines."
  (interactive "P")
  (codex-sidebar--scroll (if count (prefix-numeric-value count)
                           (max 1 (/ (window-body-height) 2)))))

(defun codex-sidebar--file-input (file)
  "Return a safe quoted path for Codex's interactive paste handler."
  (when (or (string-match-p "[[:cntrl:]]" (expand-file-name file)) (file-remote-p file)
            (not (file-regular-p file)) (not (file-readable-p file)))
    (user-error "Choose a readable local file without control characters"))
  (let* ((path (expand-file-name file))
         (quoted (concat "\"" (replace-regexp-in-string "[\"\\\\]" "\\\\\\&" path) "\"")))
    ;; An image needs a paste event of its own with no surrounding text.
    (if (member (downcase (or (file-name-extension path) "")) '("png" "jpg" "jpeg" "webp" "gif"))
        quoted
      (concat " " quoted " "))))

(defun codex-sidebar-attach-file (file)
  "Attach an image or insert a local FILE reference without submitting."
  (interactive "fCodex file or image: ")
  (codex-sidebar--terminal-input (codex-sidebar--file-input file) t))

(defconst codex-sidebar--mac-pasteboard-script
  "ObjC.import('AppKit');
const board = $.NSPasteboard.generalPasteboard;
const files = [];
const items = board.pasteboardItems;
for (let i = 0; i < items.count; i++) {
  const url = ObjC.unwrap(items.objectAtIndex(i).stringForType('public.file-url'));
  if (url && url.startsWith('file:///')) {
    files.push(ObjC.unwrap($.NSURL.URLWithString(url).path));
  }
}
const image = board.availableTypeFromArray(['public.png', 'public.tiff', 'public.jpeg']);
JSON.stringify(files.length ? files : (ObjC.unwrap(image) ? 'image' : null));"
  "Read Finder file URLs or identify an image without reading its bytes.")

(defun codex-sidebar--clipboard ()
  "Return local macOS file names, the symbol `image', or nil."
  (if (eq system-type 'darwin)
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8-unix))
          (unless (zerop (call-process "/usr/bin/osascript" nil '(t nil) nil
                                       "-l" "JavaScript" "-e"
                                       codex-sidebar--mac-pasteboard-script))
            (user-error "Could not read the pasteboard.  Use C-c C-f to select a file"))
          (goto-char (point-min))
          (let ((data (json-parse-buffer :array-type 'list :null-object nil)))
            (if (equal data "image") 'image data))))
    (when (seq-some (lambda (type) (string-prefix-p "image/" (format "%s" type)))
                    (gui-get-selection 'CLIPBOARD 'TARGETS))
      'image)))

(defcustom codex-sidebar-clipboard-function #'codex-sidebar--clipboard
  "Function to identify an image or files on the system clipboard.
Return the symbol `image' for a bitmap, a list of local file names, or nil."
  :type 'function)

(defun codex-sidebar-attach-clipboard ()
  "Paste copied files or ask Codex to attach a clipboard image.
Leave the prompt in the composer for review."
  (interactive)
  (pcase (funcall codex-sidebar-clipboard-function)
    ('image (codex-sidebar--terminal-input "\C-v"))
    ((and (pred consp) files)
     ;; Validate the entire selection before pasting the first item.
     (dolist (input (mapcar #'codex-sidebar--file-input files))
       (codex-sidebar--terminal-input input t)))
    (_ (user-error "Copy an image or Finder files, or choose a file with C-c C-f"))))

(defvar codex-sidebar-terminal-mode-map
  (let ((map (make-sparse-keymap)))
    (dotimes (n 9)
      (define-key map (kbd (format "C-c %d" (1+ n))) #'codex-sidebar-select-tab))
    (define-key map (kbd "C-c C-v") #'codex-sidebar-attach-clipboard)
    (define-key map (kbd "C-c C-f") #'codex-sidebar-attach-file)
    (define-key map (kbd "C-c ]") #'codex-sidebar-next-tab)
    (define-key map (kbd "C-c [") #'codex-sidebar-previous-tab)
    map))

(define-minor-mode codex-sidebar-terminal-mode
  "Show open chat tabs and provide Codex-specific terminal keys."
  :lighter nil
  (cond
   ((and codex-sidebar-terminal-mode (not codex-sidebar--tab-order))
    (setq codex-sidebar--tab-order (cl-incf codex-sidebar--tab-counter)
          codex-sidebar--old-tab-line (cons tab-line-format tab-line-tabs-function))
    (setq-local tab-line-tabs-function #'codex-sidebar--tabs
                tab-line-format '(:eval (codex-sidebar--format-tabs))))
   ((and (not codex-sidebar-terminal-mode) codex-sidebar--tab-order)
    (setq-local tab-line-format (car codex-sidebar--old-tab-line)
                tab-line-tabs-function (cdr codex-sidebar--old-tab-line))
    (setq codex-sidebar--tab-order nil codex-sidebar--old-tab-line nil)))
  (when (bound-and-true-p evil-local-mode)
    (evil-normalize-keymaps))
  (force-mode-line-update t))

(with-eval-after-load 'evil
  (evil-define-key* '(normal insert) codex-sidebar-terminal-mode-map
    (kbd "C-y") #'codex-sidebar-scroll-line-up
    (kbd "C-e") #'codex-sidebar-scroll-line-down
    (kbd "C-u") #'codex-sidebar-scroll-up
    (kbd "C-d") #'codex-sidebar-scroll-down)
  (evil-define-key* 'normal codex-sidebar-terminal-mode-map
    "gt" #'codex-sidebar-next-tab
    "gT" #'codex-sidebar-previous-tab))

(defun codex-sidebar--terminal-exit (buffer _event)
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq codex-sidebar--starting (delete codex-sidebar-project-root codex-sidebar--starting))))
  (codex-sidebar--schedule-refresh))

(defun codex-sidebar--terminal-sentinel (process event)
  ;; vterm's sentinel reads buffer-local settings, but can be called with an
  ;; unrelated buffer current.  Honor the Codex terminal's exit cleanup setting.
  (when-let* ((buffer (process-buffer process)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer (vterm--sentinel process event)))))

(defun codex-sidebar-register-project (directory)
  "Add DIRECTORY's enclosing Git repository to Projectile's known projects.
Ordinary directories are left alone.  A Git worktree's .git file also
counts as a repository, and Projectile's ignored projects are respected."
  (unless (file-remote-p directory)
    (when-let* ((root (locate-dominating-file directory ".git")))
      (projectile-add-known-project (codex-sidebar--directory root)))))

(defun codex-sidebar--start-vterm (args)
  "Run Codex with ARGS in the current buffer via vterm."
  (unless (require 'vterm nil t)
    (user-error "Install vterm or set codex-sidebar-terminal-backend to ghostel"))
  (let ((vterm-shell (mapconcat #'shell-quote-argument
                                (cons codex-sidebar-executable args) " "))
        (vterm-exit-functions (cons #'codex-sidebar--terminal-exit vterm-exit-functions))
        (vterm-kill-buffer-on-exit t)
        (vterm-buffer-name-string nil))
    (vterm-mode)
    (setq-local vterm-kill-buffer-on-exit t
                vterm-buffer-name-string nil
                vterm-eval-cmds nil
                vterm-enable-manipulate-selection-data-by-osc52 nil)
    (add-hook 'vterm-exit-functions #'codex-sidebar--terminal-exit nil t)
    (set-process-sentinel (get-buffer-process (current-buffer))
                          #'codex-sidebar--terminal-sentinel)))

(defun codex-sidebar--start-ghostel (args)
  "Run Codex with literal ARGS in the current buffer via libghostty-vt."
  (unless (and (require 'ghostel nil t) (fboundp 'ghostel-exec))
    (user-error "Install Ghostel with ghostel-exec or select the vterm backend"))
  ;; Ghostel owns the native PTY event pipe and its sentinel.
  (ghostel-exec (current-buffer) codex-sidebar-executable args)
  (setq-local ghostel-kill-buffer-on-exit t
              ghostel-buffer-name-function nil
              ghostel-eval-cmds nil
              ghostel-enable-osc52 nil)
  (add-hook 'ghostel-exit-functions #'codex-sidebar--terminal-exit nil t))

(defun codex-sidebar--forget-terminal ()
  "Forget a manually killed terminal, including a pending new chat."
  (when (eq (gethash codex-sidebar-thread-id codex-sidebar--terminals)
            (current-buffer))
    (remhash codex-sidebar-thread-id codex-sidebar--terminals)
    (codex-sidebar--terminal-exit (current-buffer) nil)))

(defun codex-sidebar--launch (thread root fresh)
  "Display and start THREAD in ROOT, omitting resume for a FRESH chat."
  (unless (executable-find codex-sidebar-executable)
    (user-error "Cannot find %s" codex-sidebar-executable))
  (let* ((id (gethash "id" thread))
         (args (append (unless fresh '("resume")) (list "--cd" root)
                       (when codex-sidebar-remote-endpoint
                         (list "--remote" codex-sidebar-remote-endpoint))
                       codex-sidebar-cli-arguments (unless fresh (list id))))
         (layout (current-window-configuration))
         (buffer (generate-new-buffer
                  (format "*codex %s %.8s*"
                          (file-name-nondirectory (directory-file-name root)) id)))
         started)
    (unwind-protect
        (progn
          ;; Both terminal emulators size the PTY from the displayed window.
          (pop-to-buffer buffer '((display-buffer-use-some-window display-buffer-pop-up-window)))
          (setq default-directory root)
          (pcase codex-sidebar-terminal-backend
            ('ghostel (codex-sidebar--start-ghostel args))
            ('vterm (codex-sidebar--start-vterm args))
            (_ (user-error "Unknown Codex terminal backend: %s" codex-sidebar-terminal-backend)))
          ;; The server may have assigned a real ID while the terminal started.
          (setq-local codex-sidebar-thread-id (gethash "id" thread)
                      codex-sidebar-project-root root)
          (add-hook 'kill-buffer-hook #'codex-sidebar--forget-terminal nil t)
          (puthash codex-sidebar-thread-id buffer codex-sidebar--terminals)
          (setq started t)
          (codex-sidebar-terminal-mode 1)
          (run-hooks 'codex-sidebar-terminal-hook))
      (unless started
        (when (buffer-live-p buffer) (kill-buffer buffer))
        (set-window-configuration layout)))))

(defun codex-sidebar--open-thread (thread &optional fresh)
  "Show THREAD's live terminal, or open it with the configured backend.
If FRESH, start a new chat."
  (let* ((id (codex-sidebar--get thread "id"))
         (root (codex-sidebar--thread-root thread))
         (existing (codex-sidebar--live-buffer id)))
    (if existing
        (pop-to-buffer existing '((display-buffer-use-some-window display-buffer-pop-up-window)))
      (unless (and root (file-directory-p root))
        (user-error "Chat directory no longer exists: %s" root))
      (when-let* ((old (gethash id codex-sidebar--terminals)))
        (when (buffer-live-p old) (kill-buffer old)))
      (codex-sidebar--launch thread root fresh))
    (run-hook-with-args 'codex-sidebar-project-open-hook root)
    (codex-sidebar--render)))

(defun codex-sidebar-new-chat (&optional root)
  "Start a fresh CLI chat in ROOT, then adopt its app-server thread ID."
  (interactive)
  (setq root (or root codex-sidebar--selected))
  (unless (and root (file-directory-p root)) (user-error "Select an existing project first"))
  (setq root (codex-sidebar--directory root))
  (when (member root codex-sidebar--starting) (user-error "Codex is still starting for this project"))
  (push root codex-sidebar--starting)
  (codex-sidebar--request
   ;; Ensure our subscription is initialized before the CLI announces its chat.
   "thread/loaded/list" (make-hash-table :test #'equal)
   (lambda (_result)
     (let ((thread (make-hash-table :test #'equal)))
       (puthash "cwd" root thread)
       (puthash "id" (format "pending:%s:%s" (float-time) (cl-incf codex-sidebar--sequence)) thread)
       (push thread codex-sidebar--drafts)
       (push thread codex-sidebar--threads)
       (condition-case err
           (codex-sidebar--open-thread thread t)
         ((error quit)
          (unless (codex-sidebar--live-buffer (gethash "id" thread))
            (setq codex-sidebar--starting (delete root codex-sidebar--starting)
                  codex-sidebar--drafts (delq thread codex-sidebar--drafts)
                  codex-sidebar--threads (delq thread codex-sidebar--threads)))
          (signal (car err) (cdr err))))))
   (lambda (error-text)
     (setq codex-sidebar--starting (delete root codex-sidebar--starting))
     (codex-sidebar--error error-text))))

(defun codex-sidebar--read-chat (show-ids)
  "Offer chat titles and directories in history order, with IDs if SHOW-IDS."
  (let* ((counts (make-hash-table :test #'equal))
         (codex-sidebar--directory-cache (make-hash-table :test #'equal))
         (candidates
          (mapcar (lambda (thread)
                    (let* ((root (codex-sidebar--thread-root thread))
                           (label (format "%s  [%s]" (codex-sidebar--title thread)
                                          (if root (abbreviate-file-name root)
                                            "unknown directory"))))
                      (cl-incf (gethash label counts 0))
                      (cons label thread)))
                  codex-sidebar--threads))
         (completion-extra-properties '(:display-sort-function identity
                                        :cycle-sort-function identity)))
    (dolist (pair candidates)
      (when (or show-ids (> (gethash (car pair) counts) 1))
        (setcar pair (concat (car pair) "  " (gethash "id" (cdr pair))))))
    (if (null candidates)
        (message "No saved Codex chats")
      (let ((choice (completing-read "Codex chat: " candidates nil t)))
        (when-let* ((thread (cdr (assoc choice candidates))))
          (codex-sidebar--open-thread thread))))))

;;;###autoload
(defun codex-sidebar-search (&optional show-ids)
  "Find a chat by title or project, even before opening the sidebar.
With prefix SHOW-IDS, include full IDs for all chats, not just duplicates."
  (interactive "P")
  (if codex-sidebar--threads
      (codex-sidebar--read-chat show-ids)
    (let ((window (selected-window))
          (buffer (window-buffer)))
      (message "Loading Codex chats…")
      (codex-sidebar-refresh
       (lambda ()
         ;; Don't enter the minibuffer in a process filter or steal focus
         ;; if the user moved elsewhere while waiting for the first page.
         (run-at-time 0 nil
                      (lambda ()
                        (when (and (eq window (selected-window))
                                   (eq buffer (window-buffer))
                                   (not (active-minibuffer-window)))
                          (codex-sidebar--read-chat show-ids)))))))))

(defun codex-sidebar-rename-chat ()
  "Rename the saved chat on the current line."
  (interactive)
  (let* ((thread (plist-get (codex-sidebar--entry) :thread))
         (id (codex-sidebar--get thread "id")))
    (unless id (user-error "Choose a chat"))
    (let ((name (read-string "Chat title: " (codex-sidebar--title thread))))
      (when (string-empty-p (string-trim name)) (user-error "Title cannot be empty"))
      (codex-sidebar--request "thread/name/set" `((threadId . ,id) (name . ,name))
                             (lambda (_result) (puthash "name" name thread) (codex-sidebar--render))))))

(defun codex-sidebar-archive-chat ()
  "Archive the chat on the current line, asking first."
  (interactive)
  (let* ((thread (plist-get (codex-sidebar--entry) :thread)) (id (codex-sidebar--get thread "id")))
    (unless id (user-error "Choose a chat"))
    (when (codex-sidebar--live-buffer id) (user-error "Close this chat's terminal before archiving"))
    (when (yes-or-no-p (format "Archive %s? " (codex-sidebar--title thread)))
      (if (cl-find id codex-sidebar--drafts :key (lambda (draft) (gethash "id" draft)) :test #'equal)
          (progn
            (setq codex-sidebar--drafts
                  (cl-remove id codex-sidebar--drafts :key (lambda (draft) (gethash "id" draft)) :test #'equal))
            (codex-sidebar-refresh))
        (codex-sidebar--request "thread/archive" `((threadId . ,id))
                               (lambda (_result) (codex-sidebar-refresh)))))))

(defvar codex-sidebar-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "RET") #'codex-sidebar-activate)
    (define-key map (kbd "TAB") #'codex-sidebar-toggle-project)
    (define-key map (kbd "n") #'codex-sidebar-new-chat)
    (define-key map (kbd "g") #'codex-sidebar-refresh)
    (define-key map (kbd "p") #'codex-sidebar-select-project)
    (define-key map (kbd "/") #'codex-sidebar-search)
    (define-key map (kbd "r") #'codex-sidebar-rename-chat)
    (define-key map (kbd "a") #'codex-sidebar-archive-chat)
    (define-key map [mouse-1] (lambda (event) (interactive "e") (mouse-set-point event) (codex-sidebar-activate)))
    map))

(define-derived-mode codex-sidebar-mode special-mode "Codex"
  "Navigate saved Codex chats grouped by Projectile project."
  (setq-local truncate-lines t cursor-type 'box))

;; Give Evil a local prefix map for g.  Overriding the whole special-mode
;; map would mask gg and other motion keys, including Doom's leader.
(with-eval-after-load 'evil
  (evil-set-initial-state 'codex-sidebar-mode 'motion)
  (evil-define-key* 'motion codex-sidebar-mode-map
    "j" #'codex-sidebar-next-entry
    "k" #'codex-sidebar-previous-entry
    "h" #'codex-sidebar-parent
    "l" #'codex-sidebar-expand-or-open
    "gg" #'codex-sidebar-first-entry
    "G" #'codex-sidebar-last-entry
    "gr" #'codex-sidebar-refresh
    "q" #'quit-window
    (kbd "RET") #'codex-sidebar-activate
    (kbd "TAB") #'codex-sidebar-toggle-project
    "n" #'codex-sidebar-new-chat
    "p" #'codex-sidebar-select-project
    "/" #'codex-sidebar-search
    "r" #'codex-sidebar-rename-chat
    "a" #'codex-sidebar-archive-chat))

(provide 'codex-sidebar)
;;; codex-sidebar.el ends here
