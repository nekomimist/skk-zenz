;;; skk-zenz.el --- Neural kana-kanji conversion for DDSKK with zenz -*- lexical-binding: t -*-

;; Copyright (C) 2026 Hiroyuki Ishikura

;; Author: Hiroyuki Ishikura
;; Version: 0.3.0
;; Package-Requires: ((emacs "29.1") (ddskk "17.1"))
;; Keywords: i18n, input method, japanese
;; SPDX-License-Identifier: MIT

;;; Commentary:

;; skk-zenz adds conversion candidates from the zenz language model to
;; DDSKK.  The model runs locally in `zenz-server', a separate process
;; that skk-zenz starts on first use and talks to over a pipe.
;;
;; Enable it with:
;;
;;   (require 'skk-zenz)
;;   (skk-zenz-mode 1)
;;
;; `skk-zenz-mode' adds two entries to `skk-search-prog-list':
;;
;; - At the head, `(skk-zenz-search :long)' converts readings of at
;;   least `skk-zenz-min-length' characters before any dictionary.
;; - At the tail, `(skk-zenz-search :fallback)' offers candidates after
;;   the dictionary candidates run out, before dictionary registration.
;;
;; Words confirmed from zenz candidates for long readings are not added
;; to the personal dictionary; words from fallback candidates are learned
;; as usual (see `skk-zenz-learn-fallback').
;;
;; With `skk-zenz-rerank' set, the mode also merges the dictionary
;; programs into one `skk-zenz-rerank-search' entry, which reorders
;; dictionary candidates by how well zenz thinks they fit the context.
;;
;; If `zenz-server' or the model is missing, skk-zenz offers to download
;; them into `skk-zenz-install-directory' when `skk-mode' is first
;; turned on (see `skk-zenz-auto-install'); `skk-zenz-install' does the
;; same on demand.
;;
;; See docs/ARCHITECTURE.md for the design.

;;; Code:

(require 'skk)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'skk-zenz-contextual)

(defgroup skk-zenz nil
  "Kana-kanji conversion with the zenz language model."
  :group 'skk
  :prefix "skk-zenz-")

(defconst skk-zenz-protocol-version 2
  "Protocol version this client speaks.  Must match `zenz-server'.")

(defconst skk-zenz-version "0.3.0"
  "Version of skk-zenz.  Must match the Version header.
It also names the `zenz-server' release that `skk-zenz-install'
downloads.")

(defconst skk-zenz--directory
  (file-name-directory (or load-file-name buffer-file-name default-directory))
  "Directory skk-zenz was loaded from.")

(defcustom skk-zenz-server-program nil
  "Path to the `zenz-server' executable, or nil to find it.
If nil, use the first of: build/zenz-server in the directory skk-zenz
was loaded from, the copy `skk-zenz-install' downloaded into
`skk-zenz-install-directory', and `zenz-server' on variable `exec-path'."
  :type '(choice (const :tag "Find automatically" nil) file))

(defcustom skk-zenz-model-file nil
  "Path to the zenz GGUF model, or nil to find it.
If nil, use the first of: models/zenz-v3.2-small-Q5_K_M.gguf in the
directory skk-zenz was loaded from, and the copy `skk-zenz-install'
downloaded into `skk-zenz-install-directory'.  If neither exists,
`zenz-server' uses the ZENZ_MODEL environment variable."
  :type '(choice (const :tag "Find automatically" nil) file))

(defcustom skk-zenz-install-directory (locate-user-emacs-file "skk-zenz/")
  "Directory `skk-zenz-install' downloads `zenz-server' and the model into."
  :type 'directory)

(defcustom skk-zenz-auto-install 'ask
  "Whether to download a missing `zenz-server' or model automatically.
The check runs once per session, when `skk-mode' is first turned on
with `skk-zenz-mode' enabled.  If `ask', ask before downloading; if t,
download without asking; if nil, never download (run
`skk-zenz-install' instead)."
  :type '(choice (const :tag "Ask first" ask)
                 (const :tag "Always" t)
                 (const :tag "Never" nil)))

(defcustom skk-zenz-server-args nil
  "Extra command line arguments for `zenz-server', such as (\"--threads\" \"8\")."
  :type '(repeat string))

(defcustom skk-zenz-min-length 10
  "Minimum reading length for `(skk-zenz-search :long)'.
Readings at least this long are converted by zenz before any dictionary.
Shorter readings reach zenz only after the dictionaries.  If nil, zenz is
never consulted first."
  :type '(choice (const :tag "Never first" nil) natnum))

(defcustom skk-zenz-long-candidates 5
  "Number of candidates to request for long readings."
  :type 'natnum)

(defcustom skk-zenz-fallback-candidates 5
  "Number of candidates to request after the dictionaries run out."
  :type 'natnum)

(defcustom skk-zenz-max-score-gap 8.0
  "Drop zenz candidates whose score trails the best by more than this.
Scores are log-probabilities.  Candidates far behind the best are mostly
broken text.  If nil, all candidates are kept."
  :type '(choice (const :tag "Keep all" nil) number))

(defcustom skk-zenz-context-length 40
  "Maximum number of characters of context to send on each side.
The left context is the text before the conversion target.  The right
context is the text after it, up to the end of the line.  Zero disables
context.  `zenz-server' keeps 40 characters by default; a larger value is
passed to it with --max-context when it starts, so a change takes effect
after `skk-zenz-restart'."
  :type 'natnum)

(defcustom skk-zenz-context-skip-non-japanese t
  "If non-nil, the left context skips lines without Japanese.
The line holding the conversion target is always used.  Earlier lines are
taken only if they contain kana or kanji, so code between paragraphs, such
as an Org source block, gives way to the text above it.  At most
`skk-zenz--context-max-lines' earlier lines are examined.  If nil, the left
context is simply the characters before the target."
  :type 'boolean)

(defcustom skk-zenz-reading-regexp "\\`[ぁ-ゖゝゞー、。・！？]+\\'"
  "Regexp that a reading must match to be sent to zenz.
Okuri-ari readings never match because they end with an ASCII letter, so
zenz does not convert them.  For reranking okuri-ari candidates, the
stem reading joined with the okurigana must match instead."
  :type 'regexp)

(defcustom skk-zenz-annotation "zenz"
  "Annotation attached to zenz candidates, or nil for none."
  :type '(choice (const :tag "None" nil) string))

(defcustom skk-zenz-learn-fallback t
  "If non-nil, words confirmed from fallback candidates are learned.
Fallback candidates are those offered after the dictionary candidates.
Such words are added to the personal dictionary without the zenz
annotation, so the next conversion of the reading finds them there.
Words confirmed from candidates for long readings (see
`skk-zenz-min-length') are never learned."
  :type 'boolean)

(defcustom skk-zenz-rerank nil
  "If non-nil, `skk-zenz-mode' reranks dictionary candidates with zenz.
Enabling the mode then replaces the first run of dictionary programs in
`skk-search-prog-list' (see `skk-zenz-rerank-programs') with one
`skk-zenz-rerank-search' entry, and disabling it restores them.  Set this
before enabling the mode."
  :type 'boolean)

(defcustom skk-zenz-rerank-programs
  '(skk-search-jisyo-file skk-search-cdb-jisyo skk-search-server
    skk-okuri-search skk-search-extra-jisyo-files)
  "Search functions whose entries `skk-zenz-rerank' merges and reranks."
  :type '(repeat function))

(defcustom skk-zenz-rerank-method 'promote
  "How zenz scores reorder dictionary candidates.
`promote' moves the candidate zenz likes best to the front when its score
beats that of the first candidate by more than
`skk-zenz-rerank-threshold'; the other candidates keep their order.
`mix' sorts candidates by zenz score minus `skk-zenz-rerank-weight' times
log(1 + dictionary rank).
`contextual' promotes one word using calibrated scores and past choices
in similar contexts."
  :type '(choice (const :tag "Promote the best candidate" promote)
                 (const :tag "Sort by score and rank" mix)
                 (const :tag "Learn choices in context" contextual)))

(defcustom skk-zenz-rerank-threshold 1.0
  "Log-probability margin needed to promote a candidate.
In `contextual' this is the head candidate's log-score bonus.
For either promotion method, larger values change
the first candidate less often."
  :type 'number)

(defcustom skk-zenz-rerank-weight 1.0
  "Weight of the dictionary rank when `skk-zenz-rerank-method' is `mix'.
Larger values keep candidates closer to dictionary order."
  :type 'number)

(defcustom skk-zenz-rerank-limit 20
  "Number of leading dictionary candidates that zenz scores.
Contextual ranking can reserve slots for previously confirmed words."
  :type 'natnum)

(defcustom skk-zenz-rerank-timeout 0.3
  "Seconds to wait for scores after startup, shared by contextual requests."
  :type 'number)

(defcustom skk-zenz-rerank-learn t
  "If non-nil, reranking learns from confirmed dictionary choices.
When the confirmed word is not the first candidate after reranking and
zenz scored it below its best candidate, the difference is stored for
the reading, and later reranks of the reading add it to the word's score.
In `contextual', learn all confirmed dictionary choices instead.
The other methods keep one such word per reading.  Choosing another
candidate replaces or forgets it.  See `skk-zenz-rerank-learn-file'."
  :type 'boolean)

(defcustom skk-zenz-rerank-learn-file (locate-user-emacs-file "skk-zenz-rerank.eld")
  "File that keeps what `skk-zenz-rerank-learn' learned, or nil.
Contextual history uses the same path with a .contextual suffix.
If nil, both methods keep their data in memory only."
  :type '(choice (const :tag "Do not save" nil) file))

(defcustom skk-zenz-timeout 1.0
  "Seconds to wait for a conversion before giving up."
  :type 'number)

(defcustom skk-zenz-startup-timeout 5.0
  "Seconds to wait for `zenz-server' to load the model."
  :type 'number)

(defcustom skk-zenz-retry-interval 30
  "Seconds to wait before starting `zenz-server' again after a failure."
  :type 'number)

(defcustom skk-zenz-log-file nil
  "File to append a usage record to on each confirmed conversion, or nil.
Each record is one JSON line with the reading, the confirmed word, where
the word came from, and the zenz candidates, ranks, and timings for the
reading.  The context around the reading is not recorded.  Summarize the
file with scripts/usage_report.py to tune the settings."
  :type '(choice (const :tag "Off" nil) file))

(defcustom skk-zenz-contextual-log-file nil
  "Where to log contextual ranking experiments, or nil to disable.
Set to t for skk-zenz-contextual.jsonl under `user-emacs-directory',
or to a file name.  Records include candidate scores, confirmed words,
and successful undos.  The surrounding text is never recorded."
  :type '(choice (const :tag "Off" nil)
                 (const :tag "File in the Emacs directory" t) file))

(defcustom skk-zenz-debug nil
  "If non-nil, log protocol traffic and failures to *Messages*."
  :type 'boolean)

(defconst skk-zenz--context-max-lines 20
  "Earlier lines examined for the left context.
Used when `skk-zenz-context-skip-non-japanese' is non-nil.")

(defconst skk-zenz--japanese-regexp "[ぁ-ゖァ-ヺ一-鿿々]"
  "Regexp matching a kana or kanji character.")

(defvar skk-zenz--process nil
  "The `zenz-server' process, or nil.")

(defvar skk-zenz--ready nil
  "Non-nil once the server has sent a compatible hello line.")

(defvar skk-zenz--next-id 0
  "ID of the last request sent.")

(defvar skk-zenz--responses (make-hash-table)
  "Responses received but not yet consumed, keyed by request ID.")

(defvar skk-zenz--last-failure nil
  "Time of the last server failure, as returned by `float-time'.")

(defvar-local skk-zenz--candidates nil
  "Candidates zenz returned for the last reading, as (READING TRIGGER WORDS).
Used to decide whether a confirmed word is learned.")

(defvar-local skk-zenz--last-rerank nil
  "The last scored rerank in the conversion, as (READING TOP SCORES).
TOP is the text of the first candidate after reranking, and SCORES an
alist of (TEXT . SCORE) with zenz scores before any boost.  Used by
`skk-zenz-rerank-learn'.")

(defvar-local skk-zenz--context-pending nil
  "Contextual search awaiting confirmation: (STORE KEY PROFILE WORDS TRACE).
TRACE is the optional experiment log reference (FILE . ID).")

(defvar-local skk-zenz--context-undo nil
  "Undo data for the last confirmation: (HENKAN-LIST STORE KEY ID TRACE).")

(defvar skk-zenz--undoing nil
  "Event ID temporarily omitted from voting during a DDSKK undo.")

(defvar skk-zenz--boosts nil
  "Learned boosts as a hash table from reading to (TEXT . GAP), or nil.
nil until `skk-zenz-rerank-learn-file' has been read.")

(defvar skk-zenz--last-call nil
  "Outcome of the last request, as (:status STATUS :ms MS).
STATUS is `ok', `timeout', `error', or `unavailable'.")

(defvar-local skk-zenz--usage nil
  "Data about the conversion in progress, as (READING . PLIST).
Collected for `skk-zenz-log-file' only.")

(defconst skk-zenz--long-form '(skk-zenz-search :long)
  "Entry `skk-zenz-mode' adds to the head of `skk-search-prog-list'.")

(defconst skk-zenz--fallback-form '(skk-zenz-search :fallback)
  "Entry `skk-zenz-mode' adds to the tail of `skk-search-prog-list'.")

(defvar skk-zenz--rerank-form nil
  "The `skk-zenz-rerank-search' entry `skk-zenz-mode' added, or nil.")

(defun skk-zenz--log (format-string &rest args)
  "Log FORMAT-STRING with ARGS when `skk-zenz-debug' is non-nil."
  (when skk-zenz-debug
    (apply #'message (concat "skk-zenz: " format-string) args)))

(defun skk-zenz--fail (reason)
  "Record a server failure for REASON and tell the user."
  (setq skk-zenz--last-failure (float-time))
  (message "skk-zenz: %s" reason))

(defun skk-zenz--stderr-tail ()
  "Return the last line the server wrote to stderr, or nil."
  (let ((buf (get-buffer " *zenz-server stderr*")))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((text (string-trim (buffer-string))))
          (unless (string-empty-p text)
            (car (last (split-string text "\n")))))))))

;;; Installation

(defconst skk-zenz--model-name "zenz-v3.2-small-Q5_K_M.gguf"
  "File name of the zenz model.")

(defconst skk-zenz--model-url
  "https://huggingface.co/Miwa-Keita/zenz-v3.2-small-gguf/resolve/c67e03e07d215c869f591b274c1631170d3e11fe/ggml-model-Q5_K_M.gguf"
  "URL of the zenz model, pinned to a model repository revision.
Must match MODEL_URL in the Makefile.")

(defconst skk-zenz--model-sha256
  "29c223d4c23327b80fd13ebb5ab2555057a46317997d5da391584ffbef0db673"
  "SHA-256 of the file at `skk-zenz--model-url'.")

(defconst skk-zenz--release-url
  "https://github.com/nekomimist/skk-zenz/releases/download/"
  "Base URL of the `zenz-server' release archives.")

(defvar skk-zenz--installing nil
  "Non-nil while `skk-zenz-install' is downloading.")

(defvar skk-zenz--install-checked nil
  "Non-nil once `skk-zenz--check-install' has run in this session.")

(defun skk-zenz--local-program ()
  "Return where `make build' puts `zenz-server' in a source checkout."
  (expand-file-name "build/zenz-server" skk-zenz--directory))

(defun skk-zenz--downloaded-program ()
  "Return where `skk-zenz-install' puts `zenz-server'."
  (expand-file-name "zenz-server" skk-zenz-install-directory))

(defun skk-zenz--downloaded-model ()
  "Return where `skk-zenz-install' puts the model."
  (expand-file-name skk-zenz--model-name skk-zenz-install-directory))

(defun skk-zenz--server-program ()
  "Return the `zenz-server' executable to run, or nil if none is found.
See `skk-zenz-server-program'."
  (or skk-zenz-server-program
      (seq-find #'file-executable-p
                (list (skk-zenz--local-program) (skk-zenz--downloaded-program)))
      (executable-find "zenz-server")))

(defun skk-zenz--model-file ()
  "Return the model file to pass to `zenz-server', or nil.
See `skk-zenz-model-file'."
  (or skk-zenz-model-file
      (seq-find #'file-readable-p
                (list (expand-file-name (concat "models/" skk-zenz--model-name)
                                        skk-zenz--directory)
                      (skk-zenz--downloaded-model)))))

(defun skk-zenz--model-available-p ()
  "Return non-nil if `zenz-server' will find a model."
  (or (skk-zenz--model-file)
      (let ((env (getenv "ZENZ_MODEL")))
        (and env (not (string-empty-p env))))))

(defun skk-zenz--probe (program)
  "Return what PROGRAM --version prints, as an alist, or nil on failure."
  (with-temp-buffer
    (when (eql 0 (ignore-errors
                   (let ((default-directory (expand-file-name "~/")))
                     (call-process program nil '(t nil) nil "--version"))))
      (ignore-errors
        (json-parse-string (string-trim (buffer-string)) :object-type 'alist)))))

(defun skk-zenz--server-needed-p ()
  "Return non-nil if `zenz-server' should be downloaded.
That is when none is found, when the downloaded one is not the release
for this version of skk-zenz, or when the one on variable `exec-path' speaks
another protocol.  A server named by `skk-zenz-server-program' or built
in a source checkout is left alone."
  (let ((program (skk-zenz--server-program)))
    (cond
     ((null program) t)
     ((or skk-zenz-server-program (equal program (skk-zenz--local-program))) nil)
     ((equal program (skk-zenz--downloaded-program))
      (not (equal (alist-get 'version (skk-zenz--probe program)) skk-zenz-version)))
     (t
      (not (eql (alist-get 'protocol (skk-zenz--probe program))
                skk-zenz-protocol-version))))))

(defun skk-zenz--platform ()
  "Return the platform of the `zenz-server' release for this system, or nil."
  (let ((arch (car (split-string system-configuration "-"))))
    (and (eq system-type 'gnu/linux)
         (cond
          ((member arch '("x86_64" "amd64")) "linux-amd64")
          ((member arch '("aarch64" "arm64")) "linux-arm64")))))

(defun skk-zenz--server-url ()
  "Return the URL of the `zenz-server' release archive for this system."
  (format "%sv%s/zenz-server-v%s-%s.tar.gz"
          skk-zenz--release-url skk-zenz-version skk-zenz-version
          (skk-zenz--platform)))

(defun skk-zenz--download (url file callback)
  "Download URL into FILE in the background, then call CALLBACK.
CALLBACK receives nil on success or an error message."
  (condition-case err
      (let ((output (generate-new-buffer " *skk-zenz download*"))
            ;; The current buffer may visit a remote or deleted directory.
            (default-directory (file-name-directory file)))
        (make-process
         :name "skk-zenz-download"
         :buffer output
         :command (list "curl" "-fsSL" "--retry" "3" "-o" file url)
         :connection-type 'pipe
         :noquery t
         :sentinel
         (lambda (proc _event)
           (unless (process-live-p proc)
             (let ((text (with-current-buffer output (string-trim (buffer-string)))))
               (kill-buffer output)
               (funcall callback
                        (unless (eql (process-exit-status proc) 0)
                          (format "cannot download %s: %s" url text))))))))
    (error
     (funcall callback (format "cannot run curl: %s" (error-message-string err))))))

(defun skk-zenz--sha256 (file)
  "Return the SHA-256 of FILE as a hex string."
  (with-temp-buffer
    (set-buffer-multibyte nil)
    (insert-file-contents-literally file)
    (secure-hash 'sha256 (current-buffer))))

(defun skk-zenz--unpack-server (archive tmp dir)
  "Check ARCHIVE against ARCHIVE.sha256, extract it in TMP, and move it to DIR.
Moving within DIR replaces a running `zenz-server' safely."
  (let ((expected (with-temp-buffer
                    (insert-file-contents (concat archive ".sha256"))
                    (car (split-string (buffer-string))))))
    (unless (and expected (string= (downcase expected) (skk-zenz--sha256 archive)))
      (error "Checksum mismatch for %s" (file-name-nondirectory archive))))
  (let ((out (expand-file-name "unpacked" tmp)))
    (make-directory out)
    (unless (eql 0 (let ((default-directory tmp))
                     (call-process "tar" nil nil nil "-xzf" archive "-C" out)))
      (error "Cannot extract %s" (file-name-nondirectory archive)))
    (unless (file-executable-p (expand-file-name "zenz-server" out))
      (error "No zenz-server in %s" (file-name-nondirectory archive)))
    (dolist (file (directory-files out nil directory-files-no-dot-files-regexp))
      (rename-file (expand-file-name file out) (expand-file-name file dir) t))))

(defun skk-zenz--install-server (callback)
  "Download `zenz-server' into `skk-zenz-install-directory', then call CALLBACK.
CALLBACK receives nil on success or an error message."
  (let* ((dir (file-name-as-directory (expand-file-name skk-zenz-install-directory)))
         (url (skk-zenz--server-url))
         (tmp (progn (make-directory dir t)
                     (make-temp-file (expand-file-name "download-" dir) t)))
         (archive (expand-file-name (file-name-nondirectory url) tmp))
         (finish (lambda (err)
                   (delete-directory tmp t)
                   (funcall callback err))))
    (skk-zenz--download
     url archive
     (lambda (err)
       (if err
           (funcall finish err)
         (skk-zenz--download
          (concat url ".sha256") (concat archive ".sha256")
          (lambda (err)
            (funcall finish
                     (or err
                         (condition-case e
                             (progn (skk-zenz--unpack-server archive tmp dir) nil)
                           (error (error-message-string e))))))))))))

(defun skk-zenz--install-model (callback)
  "Download the model into `skk-zenz-install-directory', then call CALLBACK.
CALLBACK receives nil on success or an error message."
  (let* ((file (skk-zenz--downloaded-model))
         (part (concat file ".part")))
    (make-directory (file-name-directory file) t)
    (skk-zenz--download
     skk-zenz--model-url part
     (lambda (err)
       (let ((err (or err
                      (condition-case e
                          (if (string= (skk-zenz--sha256 part) skk-zenz--model-sha256)
                              (progn (rename-file part file t) nil)
                            (format "checksum mismatch for %s" skk-zenz--model-name))
                        (error (error-message-string e))))))
         (when (file-exists-p part)
           (delete-file part))
         (funcall callback err))))))

(defun skk-zenz--run-install (server model)
  "Download `zenz-server' if SERVER and the model if MODEL, in the background."
  (setq skk-zenz--installing t)
  (let* ((finish (lambda (err)
                   (setq skk-zenz--installing nil
                         skk-zenz--last-failure nil)
                   ;; The next conversion starts the new server.
                   (skk-zenz-stop)
                   (if err
                       (message "skk-zenz: %s" err)
                     (message "skk-zenz: installed into %s"
                              (abbreviate-file-name skk-zenz-install-directory)))))
         (then-model (lambda (err)
                       (cond
                        (err (funcall finish err))
                        (model
                         (message "skk-zenz: downloading the zenz model (70 MB)...")
                         (skk-zenz--install-model finish))
                        (t (funcall finish nil))))))
    (if server
        (progn
          (message "skk-zenz: downloading zenz-server...")
          (skk-zenz--install-server then-model))
      (funcall then-model nil))))

;;;###autoload
(defun skk-zenz-install ()
  "Download `zenz-server' and the model into `skk-zenz-install-directory'.
The server is the release for this version of skk-zenz.  The model is
downloaded only if no model is available (see `skk-zenz-model-file').
Both are checked against their SHA-256.  The download runs in the
background and needs curl and tar."
  (interactive)
  (when skk-zenz--installing
    (user-error "A skk-zenz download is already running"))
  (unless (skk-zenz--platform)
    (user-error "No zenz-server release for %s; build it from source"
                system-configuration))
  (skk-zenz--run-install t (not (skk-zenz--model-available-p))))

(defun skk-zenz--check-install ()
  "Offer to download a missing `zenz-server' or model, once per session.
Run from `skk-mode-hook'; see `skk-zenz-auto-install'."
  (unless (or skk-zenz--install-checked skk-zenz--installing
              noninteractive (not skk-zenz-auto-install))
    (setq skk-zenz--install-checked t)
    (condition-case err
        (let ((server (skk-zenz--server-needed-p))
              (model (not (skk-zenz--model-available-p))))
          (when (and server (not (skk-zenz--platform)))
            (message "skk-zenz: no zenz-server release for %s; build it from source"
                     system-configuration)
            (setq server nil))
          (when (or server model)
            (if (or (eq skk-zenz-auto-install t)
                    (y-or-n-p
                     (format "Download %s into %s for skk-zenz? "
                             (string-join (delq nil (list (and server "zenz-server")
                                                          (and model "the zenz model (70 MB)")))
                                          " and ")
                             (abbreviate-file-name skk-zenz-install-directory))))
                (skk-zenz--run-install server model)
              (message "skk-zenz: run M-x skk-zenz-install to download later"))))
      (error (message "skk-zenz: %s" (error-message-string err))))))

;;; Process management

(defconst skk-zenz--server-context-length 40
  "Characters of context that `zenz-server' keeps on each side by default.")

(defun skk-zenz--command ()
  "Return the command line for `zenz-server'."
  (let ((model (skk-zenz--model-file)))
    (append (list (skk-zenz--server-program))
            (and (> skk-zenz-context-length skk-zenz--server-context-length)
                 (list "--max-context" (number-to-string skk-zenz-context-length)))
            skk-zenz-server-args
            (and model (list "--model" (expand-file-name model))))))

(defun skk-zenz--scoring-model (command)
  "Identify the server and model at launch time from COMMAND."
  (let ((model (getenv "ZENZ_MODEL")))
    (cl-loop for (arg value) on (cdr command)
             when (equal arg "--model") do (setq model value))
    (let ((files (mapcar (lambda (name)
                           (when name
                             (let ((attr (file-attributes name)))
                               (list (expand-file-name name) (file-attribute-size attr)
                                     (file-attribute-modification-time attr)))))
                         (list (car command) model))))
      (secure-hash 'sha256 (prin1-to-string files)))))

(defun skk-zenz--start ()
  "Start `zenz-server' without waiting for it to become ready."
  (let ((stderr (get-buffer-create " *zenz-server stderr*"))
        (buffer (get-buffer-create " *zenz-server*"))
        (command (skk-zenz--command)))
    (with-current-buffer stderr (erase-buffer))
    (with-current-buffer buffer (erase-buffer))
    (setq skk-zenz--ready nil)
    (clrhash skk-zenz--responses)
    (setq skk-zenz--process
          (make-process :name "zenz-server"
                        :buffer buffer
                        :command command
                        :connection-type 'pipe
                        :coding 'utf-8-unix
                        :noquery t
                        :stderr stderr
                        :filter #'skk-zenz--filter
                        :sentinel #'skk-zenz--sentinel))
    (process-put skk-zenz--process 'skk-zenz-model (skk-zenz--scoring-model command))
    skk-zenz--process))

(defun skk-zenz--filter (proc string)
  "Collect output STRING from PROC and handle each complete line."
  (let ((buffer (process-buffer proc)))
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (goto-char (point-max))
        (insert string)
        (goto-char (point-min))
        (while (search-forward "\n" nil t)
          (let ((line (buffer-substring-no-properties (point-min) (1- (point)))))
            (delete-region (point-min) (point))
            (skk-zenz--handle-line proc line)))))))

(defun skk-zenz--handle-line (proc line)
  "Handle one LINE of output from PROC."
  (skk-zenz--log "<- %s" line)
  (let ((msg (condition-case nil
                 (json-parse-string line :object-type 'alist
                                    :array-type 'list
                                    :null-object nil
                                    :false-object nil)
               (json-error nil))))
    (cond
     ((not (consp msg))
      (skk-zenz--log "ignoring unexpected output: %s" line))
     ((assq 'hello msg)
      (let ((version (alist-get 'protocol msg)))
        (if (eql version skk-zenz-protocol-version)
            (setq skk-zenz--ready t)
          (skk-zenz--fail (format "protocol mismatch (server %s, client %s); %s"
                                  version skk-zenz-protocol-version
                                  "run M-x skk-zenz-install or rebuild zenz-server"))
          (delete-process proc))))
     (t
      (let ((id (alist-get 'id msg)))
        (when (integerp id)
          (puthash id msg skk-zenz--responses)))))))

(defun skk-zenz--sentinel (proc event)
  "Handle EVENT for PROC."
  (unless (process-live-p proc)
    (when (eq proc skk-zenz--process)
      (let ((was-ready skk-zenz--ready))
        (setq skk-zenz--process nil
              skk-zenz--ready nil)
        ;; Startup failures are reported by `skk-zenz--ensure-process'.
        (when was-ready
          (skk-zenz--fail (format "zenz-server exited: %s%s"
                                  (string-trim event)
                                  (if-let* ((tail (skk-zenz--stderr-tail)))
                                      (concat " (" tail ")")
                                    ""))))))))

(defun skk-zenz--ensure-process ()
  "Return a ready `zenz-server' process, starting it if needed.
Return nil if the server cannot be started or failed recently."
  (cond
   ((and (process-live-p skk-zenz--process) skk-zenz--ready)
    skk-zenz--process)
   ((or skk-zenz--installing
        (and skk-zenz--last-failure
             (< (- (float-time) skk-zenz--last-failure) skk-zenz-retry-interval)))
    nil)
   ((not (skk-zenz--server-program))
    (skk-zenz--fail "zenz-server not found; run M-x skk-zenz-install")
    nil)
   ((not (skk-zenz--model-available-p))
    (skk-zenz--fail "no zenz model; run M-x skk-zenz-install")
    nil)
   (t
    (let ((started (float-time)))
      (unless (process-live-p skk-zenz--process)
        (condition-case err
            (skk-zenz--start)
          (error
           (skk-zenz--fail (format "cannot start %s: %s"
                                   (skk-zenz--server-program)
                                   (error-message-string err))))))
      (let ((proc skk-zenz--process)
            (deadline (+ (float-time) skk-zenz-startup-timeout)))
        (while (and (process-live-p proc)
                    (not skk-zenz--ready)
                    (< (float-time) deadline))
          (accept-process-output proc 0.05 nil t))
        (cond
         (skk-zenz--ready proc)
         ((process-live-p proc)
          (skk-zenz--fail "zenz-server did not become ready in time")
          (skk-zenz-stop)
          nil)
         (proc
          ;; A protocol mismatch has already been reported.
          (unless (and skk-zenz--last-failure (>= skk-zenz--last-failure started))
            (skk-zenz--fail (format "zenz-server failed to start%s"
                                    (if-let* ((tail (skk-zenz--stderr-tail)))
                                        (concat ": " tail)
                                      ""))))
          nil)))))))

(defun skk-zenz-stop ()
  "Stop `zenz-server'."
  (interactive)
  (let ((proc skk-zenz--process))
    (setq skk-zenz--process nil
          skk-zenz--ready nil)
    (when (process-live-p proc)
      (delete-process proc))))

(defun skk-zenz-restart ()
  "Restart `zenz-server' and clear any recorded failure."
  (interactive)
  (skk-zenz-stop)
  (setq skk-zenz--last-failure nil)
  (when (skk-zenz--ensure-process)
    (message "skk-zenz: zenz-server is ready")))

(defun skk-zenz--json-encode (object)
  "Encode OBJECT as a JSON string.
Emacs 30 and later return a unibyte UTF-8 string from `json-serialize';
decode it so the process coding system encodes it exactly once."
  (let ((json (json-serialize object)))
    (if (multibyte-string-p json)
        json
      (decode-coding-string json 'utf-8))))

;; `skk-zenz--call' clears responses it did not ask for, so callers must
;; not nest requests.
(defun skk-zenz--call (request timeout &optional ready)
  "Send REQUEST to the server and wait up to TIMEOUT seconds for the reply.
REQUEST is an alist of request fields other than `id'.  Return the
response as an alist, or nil on failure, timeout, or an error response.
READY, when supplied, is the already running server process."
  (setq skk-zenz--last-call (list :status 'unavailable :ms 0))
  (when-let* ((proc (or ready (skk-zenz--ensure-process)))
              ((process-live-p proc)))
    (let* ((id (setq skk-zenz--next-id (1+ skk-zenz--next-id)))
           (line (skk-zenz--json-encode (cons (cons 'id id) request)))
           (start (float-time))
           (deadline (+ start timeout))
           response)
      (skk-zenz--log "-> %s" line)
      (process-send-string proc (concat line "\n"))
      (while (and (not (setq response (gethash id skk-zenz--responses)))
                  (process-live-p proc)
                  (< (float-time) deadline))
        (accept-process-output proc (max 0 (min 0.01 (- deadline (float-time)))) nil t))
      ;; Requests are sequential, so anything else here is a late reply.
      (clrhash skk-zenz--responses)
      (setq skk-zenz--last-call
            (list :status (cond ((null response) 'timeout)
                                ((alist-get 'error response) 'error)
                                (t 'ok))
                  :ms (round (* 1000 (- (float-time) start)))))
      (cond
       ((null response)
        (skk-zenz--log "no response for %S within %ss" (alist-get 'kana request) timeout)
        nil)
       ((alist-get 'error response)
        (message "skk-zenz: %s" (alist-get 'error response))
        nil)
       (t response)))))

(defun skk-zenz--drop-weak (candidates scores)
  "Return CANDIDATES without those far behind the best one.
SCORES are the log-probabilities of CANDIDATES, best first.  See
`skk-zenz-max-score-gap'.  If SCORES do not match CANDIDATES, keep all."
  (if (or (null skk-zenz-max-score-gap)
          (/= (length candidates) (length scores))
          (not (numberp (car scores))))
      candidates
    (let ((lowest (- (car scores) skk-zenz-max-score-gap)))
      (cl-loop for candidate in candidates
               for score in scores
               ;; The server writes an infinite score as null.
               when (and (numberp score) (>= score lowest))
               collect candidate))))

(defun skk-zenz--request (kana left right n)
  "Ask the server for N candidates for KANA with LEFT and RIGHT context.
Return a list of strings, or nil on failure or timeout."
  (when-let* ((response (skk-zenz--call
                         `((kana . ,kana) (left . ,left) (right . ,right) (n . ,n))
                         skk-zenz-timeout)))
    (let* ((candidates (alist-get 'candidates response))
           (kept (skk-zenz--drop-weak candidates (alist-get 'scores response))))
      (setq skk-zenz--last-call
            (plist-put skk-zenz--last-call :dropped (- (length candidates) (length kept))))
      (seq-filter #'stringp kept))))

(defun skk-zenz--score (kana left right texts &optional timeout ready)
  "Return zenz scores of TEXTS as conversions of KANA in context.
LEFT and RIGHT are the context.  The result lists one log-probability per
text, in order, or is nil on failure or timeout.
TIMEOUT overrides the scoring wait; READY is an already started server."
  (when-let* ((response (skk-zenz--call
                         `((op . "score") (kana . ,kana) (left . ,left) (right . ,right)
                           (candidates . ,(vconcat texts)))
                         (or timeout skk-zenz-rerank-timeout) ready))
              (scores (alist-get 'scores response)))
    (when (= (length scores) (length texts))
      ;; The server writes an infinite score as null.
      (mapcar (lambda (score) (if (numberp score) score -1.0e+INF)) scores))))

;;; SKK integration

(defun skk-zenz--marker-position (marker)
  "Return the position of MARKER if it points into the current buffer."
  (and (markerp marker)
       (eq (marker-buffer marker) (current-buffer))
       (marker-position marker)))

(defun skk-zenz--left-context ()
  "Return the text before the conversion target, without the ▽/▼ marker."
  (let ((start (skk-zenz--marker-position skk-henkan-start-point)))
    (if (or (null start) (<= skk-zenz-context-length 0))
        ""
      (let ((end (if (memq (char-before start) '(?▽ ?▼)) (1- start) start)))
        (if skk-zenz-context-skip-non-japanese
            (skk-zenz--japanese-left-context end)
          (buffer-substring-no-properties
           (max (point-min) (- end skk-zenz-context-length)) end))))))

(defun skk-zenz--japanese-left-context (end)
  "Return the left context ending at END, skipping lines without Japanese.
The text from the beginning of END's line to END is always used.  Earlier
lines are prepended while they fit, but only those containing kana or
kanji; at most `skk-zenz--context-max-lines' of them are examined.  The
result holds at most `skk-zenz-context-length' characters."
  (save-excursion
    (goto-char end)
    (let ((text (buffer-substring-no-properties (line-beginning-position) end))
          (examined 0))
      (forward-line 0)
      (while (and (< (length text) skk-zenz-context-length)
                  (< examined skk-zenz--context-max-lines)
                  (not (bobp)))
        (forward-line -1)
        (setq examined (1+ examined))
        (let ((line (buffer-substring-no-properties (point) (line-end-position))))
          (when (string-match-p skk-zenz--japanese-regexp line)
            (setq text (concat line "\n" text)))))
      (substring text (max 0 (- (length text) skk-zenz-context-length))))))

(defun skk-zenz--right-context (&optional skip)
  "Return the text after the conversion target, up to the end of the line.
SKIP characters right after the target, such as okurigana, are left out."
  (if (<= skk-zenz-context-length 0)
      ""
    (let* ((target-end (or (skk-zenz--marker-position skk-henkan-end-point) (point)))
           (eol (save-excursion (goto-char target-end) (line-end-position)))
           (beg (min (+ target-end (or skip 0)) eol))
           (end (min (+ beg skk-zenz-context-length) eol)))
      (buffer-substring-no-properties beg end))))

(defun skk-zenz--eligible-p (key trigger)
  "Return non-nil if reading KEY should be sent to zenz for TRIGGER."
  (and (stringp key)
       (null skk-okuri-char)
       (string-match-p skk-zenz-reading-regexp key)
       (let ((long (and skk-zenz-min-length
                        (>= (length key) skk-zenz-min-length))))
         (pcase trigger
           (:long long)
           ;; Long readings were already handled by the :long entry.
           (_ (not (and long (member skk-zenz--long-form skk-search-prog-list))))))))

(defun skk-zenz--existing-words ()
  "Return the candidates already in `skk-henkan-list', without annotations."
  (mapcar (lambda (candidate)
            (car (skk-treat-strip-note-from-word
                  (if (consp candidate) (car candidate) candidate))))
          skk-henkan-list))

(defun skk-zenz--filter-candidates (key candidates)
  "Remove CANDIDATES that SKK cannot show safely or that add nothing for KEY."
  (let ((existing (skk-zenz--existing-words))
        result)
    (dolist (candidate candidates)
      (unless (or (string-empty-p candidate)
                  (string= candidate key)
                  ;; ";" starts an annotation, and "(...)" would be evaluated.
                  (string-match-p "[;\n\uFFFD]" candidate)
                  (skk-lisp-prog-p candidate)
                  (member candidate existing)
                  (member candidate result))
        (push candidate result)))
    (nreverse result)))

;;;###autoload
(defun skk-zenz-search (&optional trigger)
  "Return zenz candidates for `skk-henkan-key', for `skk-search-prog-list'.
TRIGGER is :long for the entry at the head of the list and :fallback for
the entry at the tail."
  (let ((key skk-henkan-key)
        (trigger (or trigger :fallback)))
    (when (skk-zenz--eligible-p key trigger)
      (let* ((n (if (eq trigger :long)
                    skk-zenz-long-candidates
                  skk-zenz-fallback-candidates))
             (words (skk-zenz--filter-candidates
                     key
                     (skk-zenz--request key (skk-zenz--left-context)
                                        (skk-zenz--right-context) n))))
        (setq skk-zenz--candidates (list key trigger words))
        (skk-zenz--note key :zenz `(:trigger ,trigger :candidates ,words
                                    ,@skk-zenz--last-call))
        (if skk-zenz-annotation
            (mapcar (lambda (word) (concat word ";" skk-zenz-annotation)) words)
          words)))))

;;; Reranking

(defun skk-zenz--rerank-reading (key)
  "Return (READING . OKURIGANA) for scoring candidates of reading KEY.
For an okuri-nashi KEY, READING is KEY and OKURIGANA is empty.  For an
okuri-ari KEY such as \"かk\", READING joins the stem reading and
`skk-henkan-okurigana' (\"かく\"), and OKURIGANA is appended to each
candidate (\"書\" is scored as \"書く\").  Return nil if KEY may not be
reranked."
  (when (stringp key)
    (if (string-match "\\`\\([^a-z]+\\)[a-z]\\'" key)
        (let ((stem (match-string 1 key))
              (okurigana skk-henkan-okurigana))
          (when (and (stringp okurigana) (not (string-empty-p okurigana)))
            (let ((reading (concat stem okurigana)))
              (and (string-match-p skk-zenz-reading-regexp reading)
                   (cons reading okurigana)))))
      (and (null skk-okuri-char)
           (string-match-p skk-zenz-reading-regexp key)
           (cons key "")))))

(defun skk-zenz--scorable-text (word)
  "Return the text of dictionary candidate WORD to score, or nil.
Annotations are removed.  Lisp forms, which SKK evaluates, are not scored."
  (when (stringp word)
    (let ((text (car (skk-treat-strip-note-from-word word))))
      (unless (or (string-empty-p text)
                  (skk-lisp-prog-p text)
                  (string-match-p "\n" text))
        (substring-no-properties text)))))

(defun skk-zenz--rerank-words (words scores)
  "Return WORDS reordered by SCORES, following `skk-zenz-rerank-method'.
SCORES is an alist of (WORD . SCORE); words without a score keep their
positions."
  (let ((score-of (lambda (word) (cdr (assq word scores)))))
    (pcase skk-zenz-rerank-method
      ('mix
       (let* ((vec (vconcat words))
              (slots (seq-filter (lambda (i) (funcall score-of (aref vec i)))
                                 (number-sequence 0 (1- (length vec)))))
              ;; `sort' is stable, so ties keep dictionary order.
              (ranked (sort (mapcar (lambda (i)
                                      (cons (- (funcall score-of (aref vec i))
                                               (* skk-zenz-rerank-weight (log (1+ i))))
                                            (aref vec i)))
                                    slots)
                            (lambda (a b) (> (car a) (car b))))))
         (cl-loop for slot in slots
                  for entry in ranked
                  do (aset vec slot (cdr entry)))
         (append vec nil)))
      (_
       (let ((first-score (funcall score-of (car words)))
             best best-score)
         (dolist (word words)
           (let ((score (funcall score-of word)))
             (when (and score (or (null best-score) (> score best-score)))
               (setq best word
                     best-score score))))
         (if (and first-score
                  (not (eq best (car words)))
                  (> (- best-score first-score) skk-zenz-rerank-threshold))
             (cons best (seq-remove (lambda (word) (eq word best)) words))
           words))))))

(defun skk-zenz--rerank-legacy (key words)
  "Return dictionary candidates WORDS for reading KEY reordered by zenz.
Return WORDS unchanged if KEY is not eligible or scoring fails."
  (if-let* (((cdr words))
            (reading (skk-zenz--rerank-reading key)))
      (let ((okurigana (cdr reading))
            (texts nil)
            (pairs nil))
        ;; Score each distinct text once; WORDS may hold the same text with
        ;; different annotations.
        (dolist (word (seq-take words skk-zenz-rerank-limit))
          (when-let* ((text (skk-zenz--scorable-text word)))
            (unless (member text texts)
              (push text texts))
            (push (cons word text) pairs)))
        (setq texts (nreverse texts))
        (let* ((scores (and (cdr texts)
                            ;; The okurigana follows the conversion target in
                            ;; the buffer and is part of the scored text.
                            (skk-zenz--score (car reading) (skk-zenz--left-context)
                                             (skk-zenz--right-context (length okurigana))
                                             (mapcar (lambda (text) (concat text okurigana))
                                                     texts))))
               (by-text (cl-mapcar #'cons texts scores))
               (boost (and scores skk-zenz-rerank-learn
                           (gethash key (skk-zenz--boosts))))
               (result (if (null scores)
                           words
                         (skk-zenz--rerank-words
                          words
                          (mapcar (lambda (pair)
                                    (let ((score (cdr (assoc (cdr pair) by-text))))
                                      (cons (car pair)
                                            (if (equal (cdr pair) (car boost))
                                                (+ score (cdr boost))
                                              score))))
                                  pairs)))))
          (setq skk-zenz--last-rerank
                (and scores (list key (skk-zenz--word-text (car result)) by-text)))
          (when (cdr texts)
            (skk-zenz--note key :rerank
                            `(:before ,(mapcar #'skk-zenz--word-text words)
                              :after ,(mapcar #'skk-zenz--word-text result)
                              :boost ,(car boost)
                              ,@skk-zenz--last-call)))
          (unless (equal result words)
            (skk-zenz--log "reranked %s: %S" key (seq-take result 5)))
          result))
    words))

(cl-defstruct (skk-zenz--trace-scores (:constructor skk-zenz--make-trace-scores))
  file context raw neutral)
(defvar skk-zenz--trace-serial 0)

(defun skk-zenz--trace-file ()
  "Return the absolute name of the enabled contextual log, or nil."
  (pcase skk-zenz-contextual-log-file
    ('t (locate-user-emacs-file "skk-zenz-contextual.jsonl"))
    ((pred stringp) (expand-file-name skk-zenz-contextual-log-file))))

(defun skk-zenz--trace-write (ref event fields)
  "Append EVENT and FIELDS for log reference REF, returning REF on success."
  (when (and ref (equal (car ref) (skk-zenz--trace-file)))
    (condition-case err
        (let* ((file (car ref))
               (coding-system-for-write 'utf-8-unix)
               (record `((version . 1) (event . ,event) (id . ,(cdr ref))
                         (time . ,(float-time)) ,@fields))
               (line (concat (skk-zenz--json-encode record) "\n")))
          (with-file-modes #o700 (make-directory (file-name-directory file) t))
          (with-file-modes #o600 (write-region line nil file t 'silent))
          ref)
      (error (message "skk-zenz: cannot write contextual log: %s" (error-message-string err))
             nil))))

(defun skk-zenz--trace-number (score)
  "Return finite SCORE, or the JSON null marker."
  (if (and (numberp score) (< -1.0e+INF score 1.0e+INF)) score :null))

(defun skk-zenz--trace-rank (group words pool scores history top status)
  "Record GROUP's dictionary WORDS, selected POOL and SCORES.
HISTORY contains the examples seen by the ranker.  TOP and STATUS
describe the result.  Return a log reference for confirmation."
  (let* ((id (format "%s-%d-%d" (format-time-string "%s%N" before-init-time)
                     (emacs-pid) (cl-incf skk-zenz--trace-serial)))
         (raw (skk-zenz--trace-scores-raw scores))
         (neutral (skk-zenz--trace-scores-neutral scores))
         (candidates (cl-loop for word in pool
                              collect `((word . ,word)
                                        (z . ,(skk-zenz--trace-number (pop raw)))
                                        (z0 . ,(skk-zenz--trace-number (pop neutral)))))))
    (skk-zenz--trace-write
     (cons (skk-zenz--trace-scores-file scores) id) "rank"
     `((client . ,skk-zenz-version) (model . ,(or (car group) :null))
       (key . ,(nth 1 group)) (okurigana . ,(nth 2 group))
       (context . ,(or (skk-zenz--trace-scores-context scores) :null))
       (limit . ,skk-zenz-rerank-limit) (threshold . ,skk-zenz-rerank-threshold)
       (learn . ,(if skk-zenz-rerank-learn t :false))
       (history . ,(vconcat (mapcar (lambda (example) (vconcat (car example))) history)))
       (dictionary . ,(vconcat (mapcar #'skk-zenz--word-text words)))
       (candidates . ,(vconcat candidates)) (top . ,(skk-zenz--word-text top))
       (top_index . ,(skk-zenz--rank top words))
       (status . ,(symbol-name status))))))

(defun skk-zenz--neutral-scores (proc kana texts raw empty deadline)
  "Get neutral scores for KANA and TEXTS from PROC before DEADLINE.
When EMPTY, RAW already contains the requested scores."
  (let ((cache (or (process-get proc 'skk-zenz-neutral)
                   (let ((table (make-hash-table :test #'equal)))
                     (process-put proc 'skk-zenz-neutral table)
                     table))))
    (if empty
        (cl-mapc (lambda (text score) (puthash (cons kana text) score cache)) texts raw)
      (let ((missing (seq-remove (lambda (text) (gethash (cons kana text) cache)) texts))
            (remaining (- deadline (float-time))))
        (when (and missing (> remaining 0))
          (let ((scores (skk-zenz--score kana "" "" missing remaining proc)))
            (cl-mapc (lambda (text score) (puthash (cons kana text) score cache))
                     missing scores)))))
    (mapcar (lambda (text) (gethash (cons kana text) cache)) texts)))

(defun skk-zenz--context-score (proc reading pool history &optional trace)
  "Score POOL for READING using PROC and HISTORY.
Return (BEST PROFILE) when the head and a rival could be scored.
Record the total scoring time in `skk-zenz--last-call'.
When TRACE is supplied, retain the scores for the experiment log."
  (let* ((kana (car reading))
         (okuri (cdr reading))
         (texts (mapcar (lambda (word) (concat word okuri)) pool))
         (left (skk-zenz--left-context))
         (right (skk-zenz--right-context (length okuri)))
         (empty (and (string-empty-p left) (string-empty-p right)))
         (start (float-time))
         (deadline (+ start skk-zenz-rerank-timeout))
         (raw (skk-zenz--score kana left right texts skk-zenz-rerank-timeout proc))
         (scores (seq-filter (lambda (pair) (> (cdr pair) -1.0e+INF))
                             (cl-mapcar #'cons pool raw))))
    (when trace
      (setf (skk-zenz--trace-scores-context trace) (if empty :false t)
            (skk-zenz--trace-scores-raw trace) raw))
    (when (and (cdr scores) (equal (caar scores) (car pool)))
      (let* ((profile (unless empty (skk-zenz--distribution scores)))
             (neutral (skk-zenz--neutral-scores proc kana texts raw empty deadline))
             (by-text (cl-mapcar #'cons pool neutral))
             (aligned (mapcar (lambda (pair) (cdr (assoc (car pair) by-text))) scores))
             (complete (seq-every-p (lambda (x) (and x (> x -1.0e+INF))) aligned))
             (best (if complete
                       (skk-zenz--context-winner scores aligned
                                                 skk-zenz-rerank-threshold profile history)
                     (car (skk-zenz--rerank-words (mapcar #'car scores) scores)))))
        (when trace (setf (skk-zenz--trace-scores-neutral trace) neutral))
        (setq skk-zenz--last-call (list :status 'ok :ms (round (* 1000 (- (float-time) start)))
                                        :baseline (if complete 'ok 'raw)))
        (list best profile)))))

(defun skk-zenz--context-rerank (key reading words)
  "Rank dictionary WORDS for KEY and its validated READING with history."
  (if-let* (((skk-zenz--scorable-text (car words)))
            ((>= skk-zenz-rerank-limit 2))
            (all (delete-dups (delq nil (mapcar #'skk-zenz--scorable-text words))))
            ((cdr all)))
      (let* ((trace (when-let* ((file (skk-zenz--trace-file)))
                      (skk-zenz--make-trace-scores :file file)))
             (proc (skk-zenz--ensure-process))
             (store (and proc skk-zenz-rerank-learn
                         (condition-case err
                             (skk-zenz--history-store skk-zenz-rerank-learn-file)
                           (error (message "skk-zenz: %s" (error-message-string err))
                                  nil))))
             (group (and (or store trace)
                         (list (and proc (or (process-get proc 'skk-zenz-model)
                                             (skk-zenz--scoring-model (process-command proc))))
                               (substring-no-properties key)
                               (substring-no-properties (cdr reading)))))
             (examples (and store (gethash group (skk-zenz--history-store-table store))))
             (history (if skk-zenz--undoing
                          (cl-remove skk-zenz--undoing examples :test #'equal :key #'car)
                        examples))
             (pool (skk-zenz--context-pool all history skk-zenz-rerank-limit))
             (choice (and proc (skk-zenz--context-score proc reading pool history trace)))
             (best (and choice (seq-find (lambda (w) (equal (skk-zenz--scorable-text w)
                                                            (car choice)))
                                         words)))
             (result (if (and best (not (eq best (car words))))
                         (cons best (remq best words))
                       words))
             (ref (when trace
                    (skk-zenz--trace-rank
                     group words pool trace history (car result)
                     (cond ((not proc) 'unavailable)
                           (choice (plist-get skk-zenz--last-call :baseline))
                           ((eq (plist-get skk-zenz--last-call :status) 'ok) 'unscorable)
                           (t (plist-get skk-zenz--last-call :status)))))))
        ;; DDSKK can destructively remove the confirmed word from its list.
        (when (or (and choice store) ref)
          (setq skk-zenz--context-pending
                (list (and choice store) group (cadr choice) (copy-sequence words) ref)))
        (when (and proc skk-zenz-log-file)
          (skk-zenz--note key :rerank
                          `(:before ,(mapcar #'skk-zenz--word-text words)
                            :after ,(mapcar #'skk-zenz--word-text result)
                            ,@skk-zenz--last-call)))
        result)
    words))

(defun skk-zenz--rerank (key words)
  "Rerank dictionary WORDS for KEY with the configured method."
  (setq skk-zenz--context-pending nil
        skk-zenz--last-rerank nil)
  (if (eq skk-zenz-rerank-method 'contextual)
      (if-let* ((reading (skk-zenz--rerank-reading key)))
          (skk-zenz--context-rerank key reading words)
        words)
    (skk-zenz--rerank-legacy key words)))

;;;###autoload
(defun skk-zenz-rerank-search (programs)
  "Merge the candidates of search PROGRAMS and rerank them with zenz.
PROGRAMS is a list of `skk-search-prog-list' entries, usually dictionary
searches.  All of them are evaluated at once, their candidates merged in
order without duplicates, and the result reordered by how well each
candidate fits the context according to zenz (see
`skk-zenz-rerank-method').  If zenz is unavailable, the merged candidates
are returned in dictionary order."
  (let (words)
    (dolist (program programs)
      ;; `skk-nunion' modifies its first argument; copy what programs return.
      (setq words (skk-nunion words (copy-sequence (eval program)))))
    (skk-zenz--rerank skk-henkan-key words)))

(defun skk-zenz--dictionary-form-p (form)
  "Return non-nil if search program FORM calls one of `skk-zenz-rerank-programs'."
  (memq (car-safe form) skk-zenz-rerank-programs))

(defun skk-zenz--wrap-dictionaries (programs)
  "Return PROGRAMS with the first run of dictionary programs merged.
The run is replaced by one `skk-zenz-rerank-search' entry, which is also
stored in `skk-zenz--rerank-form'.  Return PROGRAMS unchanged if it has
no dictionary program or already calls `skk-zenz-rerank-search'."
  (let ((start (cl-position-if #'skk-zenz--dictionary-form-p programs)))
    (if (or (null start)
            (seq-some (lambda (form) (eq (car-safe form) 'skk-zenz-rerank-search))
                      programs))
        programs
      (let ((end (or (cl-position-if-not #'skk-zenz--dictionary-form-p programs
                                         :start start)
                     (length programs))))
        (setq skk-zenz--rerank-form
              `(skk-zenz-rerank-search ',(seq-subseq programs start end)))
        (append (seq-take programs start)
                (list skk-zenz--rerank-form)
                (seq-drop programs end))))))

(defun skk-zenz--unwrap-dictionaries (programs)
  "Return PROGRAMS with the entry in `skk-zenz--rerank-form' expanded again."
  (prog1 (mapcan (lambda (form)
                   (if (eq form skk-zenz--rerank-form)
                       (copy-sequence (cadr (cadr form)))
                     (list form)))
                 programs)
    (setq skk-zenz--rerank-form nil)))

;;; Learning

(defun skk-zenz--word-trigger (word)
  "Return the trigger (:long or :fallback) if confirmed WORD came from zenz.
WORD may carry an annotation.  Return nil for words from elsewhere."
  (let* ((pair (skk-treat-strip-note-from-word word))
         (candidate (car pair))
         (note (cdr pair)))
    (pcase-let ((`(,key ,trigger ,words) skk-zenz--candidates))
      (and (equal key skk-henkan-key)
           (member candidate words)
           ;; With annotations on, an unannotated word came from a dictionary.
           (or (null skk-zenz-annotation) (equal note skk-zenz-annotation))
           trigger))))

(defun skk-zenz--exclude-word-p (word)
  "Return non-nil if confirmed WORD should not be learned.
Used in `skk-search-excluding-word-pattern-function'."
  (pcase (skk-zenz--word-trigger word)
    (:long t)
    (:fallback (not skk-zenz-learn-fallback))))

(defun skk-zenz--strip-annotation (args)
  "Remove the zenz annotation from the word in ARGS of `skk-update-jisyo'.
DDSKK stores the confirmed word with its annotation, which would make
learned words show the zenz annotation when they later come from the
personal dictionary."
  (let ((word (car args)))
    (if (and skk-zenz-annotation (stringp word) (skk-zenz--word-trigger word))
        (cons (car (skk-treat-strip-note-from-word word)) (cdr args))
      args)))

;;; Rerank learning

(defun skk-zenz--boosts ()
  "Return the table of learned boosts.
The first call reads `skk-zenz-rerank-learn-file'."
  (or skk-zenz--boosts
      (let ((table (make-hash-table :test #'equal))
            (file skk-zenz-rerank-learn-file))
        (when (and file (file-readable-p file))
          (condition-case err
              (with-temp-buffer
                (let ((coding-system-for-read 'utf-8))
                  (insert-file-contents file))
                (dolist (entry (read (current-buffer)))
                  (pcase entry
                    (`(,key ,text . ,gap)
                     (when (and (stringp key) (stringp text) (numberp gap))
                       (puthash key (cons text gap) table))))))
            (error
             (message "skk-zenz: cannot read %s: %s" file (error-message-string err)))))
        (setq skk-zenz--boosts table))))

(defun skk-zenz--save-boosts ()
  "Write the learned boosts to `skk-zenz-rerank-learn-file'."
  (when-let* ((file skk-zenz-rerank-learn-file))
    (condition-case err
        (let ((entries nil))
          (maphash (lambda (key boost) (push (cons key boost) entries))
                   (skk-zenz--boosts))
          (make-directory (file-name-directory (expand-file-name file)) t)
          (let ((coding-system-for-write 'utf-8-unix)
                (print-length nil)
                (print-level nil))
            (with-temp-file file
              (insert ";; Rerank boosts learned by skk-zenz.  -*- lisp-data -*-\n"
                      ";; (READING TEXT . GAP)\n")
              (pp (sort entries (lambda (a b) (string< (car a) (car b))))
                  (current-buffer)))))
      (error
       (message "skk-zenz: cannot write %s: %s" file (error-message-string err))))))

(defun skk-zenz--learn-choice (key text)
  "Learn from confirming TEXT for reading KEY after the last rerank.
Confirming the first candidate changes nothing.  Confirming another one
stores the gap between zenz's best score and TEXT's, or forgets KEY's
boost if TEXT scored best or was not scored.  Scores are taken before
any boost, so a boost never feeds into the next gap."
  (pcase-let ((`(,reading ,top ,scores) skk-zenz--last-rerank))
    (when (and (equal reading key) (not (equal text top)))
      (let* ((best (apply #'max (mapcar #'cdr scores)))
             (score (cdr (assoc text scores)))
             (new (and score (> score -1.0e+INF) (< score best)
                       (cons text (- best score))))
             (table (skk-zenz--boosts)))
        (unless (equal new (gethash key table))
          (if new
              (puthash key new table)
            (remhash key table))
          (skk-zenz--log "rerank boost for %s: %S" key new)
          (skk-zenz--save-boosts))))))

(defun skk-zenz--record-choice (&optional _arg word)
  "Learn from the confirmed word for `skk-zenz-rerank-learn'.
WORD is the word being confirmed, or nil for the current candidate.  Used
as `:before' advice on `skk-kakutei'."
  (when (and skk-zenz--last-rerank (eq skk-henkan-mode 'active))
    (when skk-zenz-rerank-learn
      (condition-case err
          (let ((word (or word (skk-get-current-candidate 'noconv))))
            (when (stringp word)
              (skk-zenz--learn-choice skk-henkan-key (skk-zenz--word-text word))))
        (error
         (message "skk-zenz: cannot learn from the choice: %s" (error-message-string err)))))
    (setq skk-zenz--last-rerank nil)))

(defun skk-zenz--context-confirm (original &optional word)
  "Run ORIGINAL and learn a completed DDSKK confirmation of WORD."
  (let ((pending (and (eq skk-henkan-mode 'active) skk-zenz--context-pending))
        (old (skk-get-last-henkan-datum 'henkan-list))
        (key skk-henkan-key)
        (okuri (or skk-henkan-okurigana "")))
    (setq skk-zenz--context-pending nil)
    (prog1 (funcall original word)
      (let ((new (skk-get-last-henkan-datum 'henkan-list)))
        (unless (eq old new)
          (setq skk-zenz--context-undo nil)
          (pcase-let ((`(,store ,group ,profile ,words ,ref) pending))
            (when (and (stringp word) (equal (cdr group) (list key okuri)))
              (let (id)
                (when-let* (((and store skk-zenz-rerank-learn
                                  (eq skk-zenz-rerank-method 'contextual)
                                  (member word words)))
                            (text (skk-zenz--scorable-text word)))
                  (setq id (list (float-time) (emacs-pid) (cl-incf skk-zenz--history-serial)))
                  (skk-zenz--change-example store group (list id text profile)))
                (when ref
                  (setq ref (skk-zenz--trace-write
                             ref "confirm"
                             `((word . ,(skk-zenz--word-text word))
                               (index . ,(skk-zenz--rank word words))
                               (example . ,(if id (vconcat id) :null))))))
                (when (or id ref)
                  (setq skk-zenz--context-undo (list new store group id ref)))))))))))

(defun skk-zenz--context-undo (original)
  "Run DDSKK undo ORIGINAL and retract the corresponding confirmation."
  (pcase-let* ((undo skk-zenz--context-undo)
               (`(,identity ,store ,group ,id ,ref) undo)
               (matches (and undo (eq identity (skk-get-last-henkan-datum 'henkan-list))))
               (skk-zenz--undoing (and matches id)))
    (if (not matches)
        (funcall original)
      (let (finished)
        (unwind-protect
            (prog1 (funcall original)
              (setq finished t)
              (when id (skk-zenz--change-example store group (list id nil nil)))
              (when ref (skk-zenz--trace-write ref "undo" nil))
              (when (eq undo skk-zenz--context-undo)
                (setq skk-zenz--context-undo nil)))
          ;; DDSKK confirms again when undo signals an error or quit.
          (unless finished (setq skk-zenz--context-pending nil)))))))

;;; Usage log

(defun skk-zenz--word-text (word)
  "Return candidate WORD without its annotation."
  (if (stringp word) (car (skk-treat-strip-note-from-word word)) word))

(defun skk-zenz--note (key property value)
  "Record PROPERTY with VALUE for the conversion of reading KEY.
Do nothing unless `skk-zenz-log-file' is non-nil."
  (when skk-zenz-log-file
    (unless (equal (car skk-zenz--usage) key)
      (setq skk-zenz--usage (list key)))
    (setcdr skk-zenz--usage (plist-put (cdr skk-zenz--usage) property value))))

(defun skk-zenz--reset-usage (&rest _)
  "Forget the usage data and the last rerank when a new conversion starts.
Used as `:before' advice on `skk-henkan'."
  (unless skk-henkan-list
    (setq skk-zenz--usage nil
          skk-zenz--last-rerank nil
          skk-zenz--context-pending nil)))

(defun skk-zenz--note-registration (word)
  "Record WORD registered in the minibuffer and return it.
Used as `:filter-return' advice on `skk-henkan-in-minibuff'."
  (when (stringp word)
    (if (nth 4 skk-zenz--context-pending)
        ;; Keep the link to the ranking, but do not learn a registration.
        (setcar skk-zenz--context-pending nil)
      (setq skk-zenz--context-pending nil))
    (skk-zenz--note skk-henkan-key :registered word))
  word)

(defun skk-zenz--rank (word words)
  "Return the position of WORD in WORDS, or :null."
  (or (seq-position words word) :null))

(defun skk-zenz--usage-record (word)
  "Return the usage record for confirming WORD, as an alist for JSON."
  (let* ((key skk-henkan-key)
         (text (skk-zenz--word-text word))
         (usage (and (equal (car skk-zenz--usage) key) (cdr skk-zenz--usage)))
         (zenz (plist-get usage :zenz))
         (rerank (plist-get usage :rerank))
         (trigger (skk-zenz--word-trigger word)))
    `((time . ,(format-time-string "%FT%T%z"))
      (key . ,key)
      (okurigana . ,(or skk-henkan-okurigana ""))
      (word . ,text)
      (index . ,skk-henkan-count)
      (source . ,(cond ((equal text (plist-get usage :registered)) "registered")
                       ((eq trigger :long) "zenz-long")
                       (trigger "zenz-fallback")
                       (t "dictionary")))
      ,@(and zenz
             `((zenz . ((trigger . ,(substring (symbol-name (plist-get zenz :trigger)) 1))
                        (status . ,(symbol-name (plist-get zenz :status)))
                        (ms . ,(plist-get zenz :ms))
                        (dropped . ,(or (plist-get zenz :dropped) 0))
                        (candidates . ,(vconcat (plist-get zenz :candidates)))
                        (rank . ,(skk-zenz--rank text (plist-get zenz :candidates)))))))
      ,@(and rerank
             (let ((before (plist-get rerank :before))
                   (after (plist-get rerank :after)))
               `((rerank . ((status . ,(symbol-name (plist-get rerank :status)))
                            (ms . ,(plist-get rerank :ms))
                            (count . ,(length before))
                            (top . ,(vconcat (seq-take after 5)))
                            (rank-before . ,(skk-zenz--rank text before))
                            (rank-after . ,(skk-zenz--rank text after))
                            ,@(when-let* ((baseline (plist-get rerank :baseline)))
                                `((baseline . ,(symbol-name baseline))))
                            (boost . ,(or (plist-get rerank :boost) :null))))))))))

(defun skk-zenz--log-confirmation (&optional _arg word)
  "Append a usage record to `skk-zenz-log-file' for the confirmed word.
WORD is the word being confirmed, or nil for the current candidate.  Used
as `:before' advice on `skk-kakutei'."
  (when (and skk-zenz-log-file (eq skk-henkan-mode 'active))
    (condition-case err
        (let ((word (or word (skk-get-current-candidate 'noconv))))
          (when (stringp word)
            (let ((coding-system-for-write 'utf-8-unix))
              (write-region (concat (skk-zenz--json-encode (skk-zenz--usage-record word))
                                    "\n")
                            nil skk-zenz-log-file t 'silent))))
      (error
       (message "skk-zenz: cannot write the usage log: %s" (error-message-string err))))
    (setq skk-zenz--usage nil)))

;;;###autoload
(define-minor-mode skk-zenz-mode
  "Toggle zenz candidates in DDSKK conversion.
When enabled, long readings are converted by zenz first, and other
readings get zenz candidates after the dictionary candidates.  If
`skk-zenz-rerank' is non-nil, dictionary candidates are also reordered
by zenz."
  :global t
  :group 'skk-zenz
  (if skk-zenz-mode
      (progn
        (unless (member skk-zenz--long-form skk-search-prog-list)
          (push skk-zenz--long-form skk-search-prog-list))
        (unless (member skk-zenz--fallback-form skk-search-prog-list)
          (setq skk-search-prog-list
                (append skk-search-prog-list (list skk-zenz--fallback-form))))
        (when skk-zenz-rerank
          (setq skk-search-prog-list (skk-zenz--wrap-dictionaries skk-search-prog-list)))
        (add-hook 'skk-search-excluding-word-pattern-function
                  #'skk-zenz--exclude-word-p)
        (add-hook 'skk-mode-hook #'skk-zenz--check-install)
        (advice-add 'skk-update-jisyo :filter-args #'skk-zenz--strip-annotation)
        (advice-add 'skk-henkan :before #'skk-zenz--reset-usage)
        (advice-add 'skk-henkan-in-minibuff :filter-return #'skk-zenz--note-registration)
        (advice-add 'skk-kakutei :before #'skk-zenz--log-confirmation)
        (advice-add 'skk-kakutei :before #'skk-zenz--record-choice)
        (advice-add 'skk-kakutei-initialize :around #'skk-zenz--context-confirm)
        (advice-add 'skk-undo-kakutei-subr :around #'skk-zenz--context-undo))
    (setq skk-search-prog-list
          (skk-zenz--unwrap-dictionaries
           (seq-remove (lambda (form)
                         (member form (list skk-zenz--long-form skk-zenz--fallback-form)))
                       skk-search-prog-list)))
    (remove-hook 'skk-search-excluding-word-pattern-function
                 #'skk-zenz--exclude-word-p)
    (remove-hook 'skk-mode-hook #'skk-zenz--check-install)
    (advice-remove 'skk-update-jisyo #'skk-zenz--strip-annotation)
    (advice-remove 'skk-henkan #'skk-zenz--reset-usage)
    (advice-remove 'skk-henkan-in-minibuff #'skk-zenz--note-registration)
    (advice-remove 'skk-kakutei #'skk-zenz--log-confirmation)
    (advice-remove 'skk-kakutei #'skk-zenz--record-choice)
    (advice-remove 'skk-kakutei-initialize #'skk-zenz--context-confirm)
    (advice-remove 'skk-undo-kakutei-subr #'skk-zenz--context-undo)
    (skk-zenz--flush-history)
    (skk-zenz-stop)))

(provide 'skk-zenz)
;;; skk-zenz.el ends here
