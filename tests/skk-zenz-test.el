;;; skk-zenz-test.el --- Tests for skk-zenz -*- lexical-binding: t -*-

;;; Commentary:

;; Most tests use tests/fake-zenz-server.el and need no model.  The test
;; tagged `model' uses the real server and model and is skipped unless
;; both exist.

;;; Code:

(require 'ert)
;; An installed DDSKK provides skk-autoloads (make install) or
;; ddskk-autoloads (package.el); the Makefile generates the former for a
;; source checkout.
(unless (require 'skk-autoloads nil t)
  (load "ddskk-autoloads" t t))
(require 'skk)
(require 'skk-zenz)

(defconst skk-zenz-test--directory
  (file-name-directory (or load-file-name buffer-file-name)))

(defconst skk-zenz-test--emacs
  (expand-file-name invocation-name invocation-directory))

(defmacro skk-zenz-test--with-server (env &rest body)
  "Run BODY with a fresh fake server started with environment ENV."
  (declare (indent 1))
  `(let ((skk-zenz-server-program skk-zenz-test--emacs)
         (skk-zenz-server-args
          (list "-Q" "--batch" "-l"
                (expand-file-name "fake-zenz-server.el" skk-zenz-test--directory)))
         ;; The fake server ignores the model.
         (skk-zenz-model-file "fake.gguf")
         (skk-zenz-annotation "zenz")
         (skk-zenz-min-length 10)
         (skk-zenz-context-length 40)
         (skk-zenz-timeout 3.0)
         (skk-zenz-startup-timeout 10.0)
         (skk-zenz-retry-interval 30)
         ;; Learned boosts stay in memory, apart from the user's file.
         (skk-zenz-rerank-learn-file nil)
         (skk-zenz--boosts (make-hash-table :test #'equal))
         (skk-zenz--history-stores (make-hash-table :test #'equal))
         (skk-search-prog-list (list skk-zenz--long-form
                                     '(skk-search-jisyo-file skk-jisyo 0 t)
                                     skk-zenz--fallback-form))
         (process-environment (append ,env process-environment))
         (inhibit-message t))
     (skk-zenz-stop)
     (setq skk-zenz--last-failure nil)
     (unwind-protect
         (progn ,@body)
       (skk-zenz-stop)
       (setq skk-zenz--last-failure nil))))

(defmacro skk-zenz-test--with-henkan (text key &rest body)
  "Run BODY in a buffer holding TEXT during conversion of KEY.
TEXT must contain \"▼\" followed by KEY; point is left after KEY."
  (declare (indent 2))
  `(with-temp-buffer
     (insert ,text)
     (goto-char (point-min))
     (search-forward "▼")
     (let ((skk-henkan-key ,key)
           (skk-okuri-char nil)
           (skk-henkan-list nil)
           (skk-henkan-start-point (point-marker))
           (skk-henkan-end-point (progn (forward-char (length ,key)) (point-marker))))
       ,@body)))

(defun skk-zenz-test--search (key &optional trigger text)
  "Run `skk-zenz-search' for KEY with TRIGGER in a buffer holding TEXT."
  (skk-zenz-test--with-henkan (or text (concat "▼" key)) key
    (skk-zenz-search trigger)))

;;; Context

(ert-deftest skk-zenz-test-context ()
  (skk-zenz-test--with-henkan "前の文▼かいとう後ろの文\n次の行" "かいとう"
    (let ((skk-zenz-context-length 40))
      (should (equal (skk-zenz--left-context) "前の文"))
      (should (equal (skk-zenz--right-context) "後ろの文")))
    (let ((skk-zenz-context-length 2))
      (should (equal (skk-zenz--left-context) "の文"))
      (should (equal (skk-zenz--right-context) "後ろ")))
    (let ((skk-zenz-context-length 0))
      (should (equal (skk-zenz--left-context) ""))
      (should (equal (skk-zenz--right-context) "")))))

(ert-deftest skk-zenz-test-context-skips-non-japanese-lines ()
  (let ((text (concat "上の段落です。\n#+begin_src elisp\n(setq foo 1)\n#+end_src\n\n"
                      ";; ▼かな")))
    (skk-zenz-test--with-henkan text "かな"
      (let ((skk-zenz-context-length 40)
            (skk-zenz-context-skip-non-japanese t))
        ;; Code and blank lines are skipped; the target's own line is kept.
        (should (equal (skk-zenz--left-context) "上の段落です。\n;; "))
        (let ((skk-zenz-context-length 5))
          (should (equal (skk-zenz--left-context) "。\n;; ")))
        (let ((skk-zenz-context-skip-non-japanese nil))
          (should (equal (skk-zenz--left-context) "in_src elisp\n(setq foo 1)\n#+end_src\n\n;; ")))))
    ;; Lines farther up than `skk-zenz--context-max-lines' are not examined.
    (skk-zenz-test--with-henkan
        (concat "遠い段落\n" (make-string skk-zenz--context-max-lines ?\n) "▼かな") "かな"
      (let ((skk-zenz-context-skip-non-japanese t))
        (should (equal (skk-zenz--left-context) ""))))
    ;; Text on the target's line is used even without Japanese.
    (skk-zenz-test--with-henkan "前の行\n(message \"▼かな" "かな"
      (let ((skk-zenz-context-skip-non-japanese t))
        (should (equal (skk-zenz--left-context) "前の行\n(message \""))))))

(ert-deftest skk-zenz-test-context-at-buffer-edges ()
  (skk-zenz-test--with-henkan "▼かな" "かな"
    (should (equal (skk-zenz--left-context) ""))
    (should (equal (skk-zenz--right-context) ""))))

;;; Eligibility

(ert-deftest skk-zenz-test-eligibility ()
  (let ((skk-zenz-min-length 5)
        (skk-okuri-char nil)
        (skk-search-prog-list (list skk-zenz--long-form skk-zenz--fallback-form)))
    (should (skk-zenz--eligible-p "きょうはいい" :long))
    (should-not (skk-zenz--eligible-p "きょう" :long))
    (should (skk-zenz--eligible-p "きょう" :fallback))
    ;; Long readings are left to the :long entry.
    (should-not (skk-zenz--eligible-p "きょうはいい" :fallback))
    (let ((skk-search-prog-list (list skk-zenz--fallback-form)))
      (should (skk-zenz--eligible-p "きょうはいい" :fallback)))
    (let ((skk-zenz-min-length nil))
      (should-not (skk-zenz--eligible-p "きょうはいい" :long))
      (should (skk-zenz--eligible-p "きょうはいい" :fallback)))
    ;; Okuri-ari, abbrev, and non-kana readings are not sent.
    (should-not (skk-zenz--eligible-p "かk" :fallback))
    (let ((skk-okuri-char "k"))
      (should-not (skk-zenz--eligible-p "か" :fallback)))
    (should-not (skk-zenz--eligible-p "abc" :fallback))
    (should-not (skk-zenz--eligible-p "" :fallback))
    (should-not (skk-zenz--eligible-p nil :fallback))))

;;; Search with the fake server

(ert-deftest skk-zenz-test-search-returns-annotated-candidates ()
  (skk-zenz-test--with-server nil
    (should (equal (skk-zenz-test--search "かな" :fallback)
                   '("かな-1;zenz" "かな-2;zenz" "かな-3;zenz" "かな-4;zenz" "かな-5;zenz")))
    (let ((skk-zenz-annotation nil)
          (skk-zenz-fallback-candidates 2))
      (should (equal (skk-zenz-test--search "かな" :fallback) '("かな-1" "かな-2"))))))

(ert-deftest skk-zenz-test-command-max-context ()
  (let ((skk-zenz-server-program "zenz-server")
        (skk-zenz-server-args '("--threads" "8"))
        (skk-zenz-model-file "/m.gguf"))
    (let ((skk-zenz-context-length 40))
      (should (equal (skk-zenz--command)
                     '("zenz-server" "--threads" "8" "--model" "/m.gguf"))))
    (let ((skk-zenz-context-length 80))
      (should (equal (skk-zenz--command)
                     '("zenz-server" "--max-context" "80" "--threads" "8"
                       "--model" "/m.gguf"))))))

(ert-deftest skk-zenz-test-drop-weak ()
  (let ((skk-zenz-max-score-gap 3))
    (should (equal (skk-zenz--drop-weak '("a" "b" "c") '(-1.0 -4.0 -4.5)) '("a" "b")))
    ;; Infinite scores arrive as nil.
    (should (equal (skk-zenz--drop-weak '("a" "b") '(-1.0 nil)) '("a")))
    ;; Missing or mismatched scores keep everything.
    (should (equal (skk-zenz--drop-weak '("a" "b") nil) '("a" "b")))
    (should (equal (skk-zenz--drop-weak '("a" "b") '(-1.0)) '("a" "b"))))
  (let ((skk-zenz-max-score-gap nil))
    (should (equal (skk-zenz--drop-weak '("a" "b") '(-1.0 -100.0)) '("a" "b")))))

(ert-deftest skk-zenz-test-search-drops-weak-candidates ()
  (skk-zenz-test--with-server nil
    (let ((skk-zenz-annotation nil)
          (skk-zenz-max-score-gap 3))
      ;; The fake server scores かな-1 .. かな-5 as 0, -2, -4, -6, -8.
      (should (equal (skk-zenz-test--search "かな" :fallback) '("かな-1" "かな-2"))))))

(ert-deftest skk-zenz-test-search-long-reading ()
  (skk-zenz-test--with-server nil
    ;; Differs from `skk-zenz-fallback-candidates' to check which one is used.
    (let ((key "きょうはいいてんきですね")
          (skk-zenz-long-candidates 3))
      (should (equal (skk-zenz-test--search key :long)
                     (mapcar (lambda (i) (format "%s-%d;zenz" key i)) '(1 2 3))))
      (should-not (skk-zenz-test--search key :fallback))
      (should-not (skk-zenz-test--search "かな" :long)))))

(ert-deftest skk-zenz-test-search-sends-context ()
  (skk-zenz-test--with-server nil
    (should (equal (skk-zenz-test--search "ぶんみゃく" :fallback "左▼ぶんみゃく右\n下")
                   '("左|右;zenz")))))

(ert-deftest skk-zenz-test-search-filters-candidates ()
  (skk-zenz-test--with-server nil
    (skk-zenz-test--with-henkan "▼ふぃるた" "ふぃるた"
      (let ((skk-henkan-list '("既存;注釈")))
        (should (equal (skk-zenz-search :fallback) '("良い;zenz")))))))

(ert-deftest skk-zenz-test-search-records-candidates ()
  (skk-zenz-test--with-server nil
    (skk-zenz-test--with-henkan "▼かな" "かな"
      (let ((skk-zenz-fallback-candidates 2))
        (skk-zenz-search :fallback)
        (should (equal skk-zenz--candidates '("かな" :fallback ("かな-1" "かな-2"))))))))

;;; Failures

(ert-deftest skk-zenz-test-timeout ()
  (skk-zenz-test--with-server nil
    (let ((skk-zenz-timeout 0.2)
          (start (float-time)))
      (should-not (skk-zenz-test--search "おそい" :fallback))
      (should (< (- (float-time) start) 0.9)))
    ;; The late reply is discarded and the next request still works.
    (should (equal (skk-zenz-test--search "かな" :fallback)
                   '("かな-1;zenz" "かな-2;zenz" "かな-3;zenz" "かな-4;zenz" "かな-5;zenz")))))

(ert-deftest skk-zenz-test-error-response ()
  (skk-zenz-test--with-server nil
    (should-not (skk-zenz-test--search "えらー" :fallback))
    (should (skk-zenz-test--search "かな" :fallback))))

(ert-deftest skk-zenz-test-server-exit-and-retry ()
  (skk-zenz-test--with-server nil
    (should-not (skk-zenz-test--search "しぬ" :fallback))
    ;; Give the sentinel a chance to run.
    (accept-process-output nil 0.2)
    (should skk-zenz--last-failure)
    ;; Within the retry interval the server is not restarted.
    (should-not (skk-zenz-test--search "かな" :fallback))
    (should-not skk-zenz--process)
    (setq skk-zenz--last-failure nil)
    (should (skk-zenz-test--search "かな" :fallback))))

(ert-deftest skk-zenz-test-startup-failure ()
  (skk-zenz-test--with-server '("FAKE_ZENZ_FAIL=1")
    (should-not (skk-zenz-test--search "かな" :fallback))
    (should skk-zenz--last-failure)))

(ert-deftest skk-zenz-test-missing-program ()
  (skk-zenz-test--with-server nil
    (let ((skk-zenz-server-program "/nonexistent/zenz-server"))
      (should-not (skk-zenz-test--search "かな" :fallback))
      (should skk-zenz--last-failure))))

(ert-deftest skk-zenz-test-protocol-mismatch ()
  (skk-zenz-test--with-server '("FAKE_ZENZ_PROTOCOL=999")
    (should-not (skk-zenz-test--search "かな" :fallback))
    (should skk-zenz--last-failure)
    (should-not skk-zenz--ready)))

;;; Reranking

(ert-deftest skk-zenz-test-rerank-words-promote ()
  (let* ((skk-zenz-rerank-method 'promote)
         (skk-zenz-rerank-threshold 2.0)
         (a "A") (b "B") (c "C") (lisp "(lisp)")
         (words (list a b c lisp)))
    ;; B beats A by more than the threshold: only B moves.
    (should (equal (skk-zenz--rerank-words words `((,a . -5.0) (,b . -1.0) (,c . -2.0)))
                   '("B" "A" "C" "(lisp)")))
    ;; Within the threshold, dictionary order is kept.
    (should (eq (skk-zenz--rerank-words words `((,a . -2.5) (,b . -1.0) (,c . -2.0)))
                words))
    ;; An unscored first candidate is never displaced.
    (should (eq (skk-zenz--rerank-words words `((,b . -1.0) (,c . -9.0))) words))))

(ert-deftest skk-zenz-test-rerank-words-mix ()
  (let* ((skk-zenz-rerank-method 'mix)
         (skk-zenz-rerank-weight 1.0)
         (a "A") (lisp "(lisp)") (b "B") (c "C")
         (words (list a lisp b c)))
    ;; Unscored words stay in their slots; the others sort by
    ;; score - log(1 + rank): A -3, B -1-log(3), C -0.5-log(4).
    (should (equal (skk-zenz--rerank-words words `((,a . -3.0) (,b . -1.0) (,c . -0.5)))
                   '("C" "(lisp)" "B" "A")))
    ;; The rank penalty keeps close calls in dictionary order.
    (should (equal (skk-zenz--rerank-words words `((,a . -1.0) (,b . -0.5) (,c . -0.9)))
                   words))))

(ert-deftest skk-zenz-test-rerank-search ()
  (skk-zenz-test--with-server nil
    (skk-zenz-test--with-henkan "▼かな" "かな"
      (let ((skk-zenz-rerank-method 'promote)
            (skk-zenz-rerank-threshold 2.0)
            (skk-zenz-rerank-timeout 3.0))
        ;; Programs are merged in order without duplicates, then 乙9 is
        ;; promoted over 甲1.
        (should (equal (skk-zenz-rerank-search '('("甲1" "乙9;注釈") '("甲1" "丙5")))
                       '("乙9;注釈" "甲1" "丙5")))
        ;; A margin at or below the threshold keeps dictionary order.
        (should (equal (skk-zenz-rerank-search '('("甲1" "乙3")))
                       '("甲1" "乙3")))
        ;; Only the first `skk-zenz-rerank-limit' candidates are scored.
        (let ((skk-zenz-rerank-limit 2))
          (should (equal (skk-zenz-rerank-search '('("甲1" "乙2" "丙9")))
                         '("甲1" "乙2" "丙9"))))
        ;; A single candidate needs no scoring.
        (should (equal (skk-zenz-rerank-search '('("甲1") nil)) '("甲1")))))))

(ert-deftest skk-zenz-test-rerank-sends-context-and-texts ()
  (let ((log (make-temp-file "skk-zenz-log")))
    (unwind-protect
        (skk-zenz-test--with-server (list (concat "FAKE_ZENZ_LOG=" log))
          (skk-zenz-test--with-henkan "左▼かな" "かな"
            (let ((skk-zenz-rerank-timeout 3.0))
              (skk-zenz-rerank-search
               '('("甲;注釈" "甲" "(concat \"x\")" "乙")))))
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8-unix))
              (insert-file-contents log))
            ;; Annotations are removed, duplicates and Lisp forms dropped.
            (should (equal (buffer-string) "かな|左|甲|乙\n"))))
      (delete-file log))))

(ert-deftest skk-zenz-test-rerank-reading ()
  (let ((skk-okuri-char nil)
        (skk-henkan-okurigana nil))
    (should (equal (skk-zenz--rerank-reading "かな") '("かな" . "")))
    (should-not (skk-zenz--rerank-reading "abc"))
    (should-not (skk-zenz--rerank-reading nil))
    ;; Okuri-ari needs the okurigana DDSKK recorded.
    (should-not (skk-zenz--rerank-reading "かk"))
    (let ((skk-henkan-okurigana "く"))
      (should (equal (skk-zenz--rerank-reading "かk") '("かく" . "く"))))
    (let ((skk-henkan-okurigana "っ"))
      (should (equal (skk-zenz--rerank-reading "いt") '("いっ" . "っ"))))
    (let ((skk-okuri-char "k"))
      (should-not (skk-zenz--rerank-reading "か")))))

(defmacro skk-zenz-test--with-okuri-henkan (text key okurigana &rest body)
  "Run BODY during okuri-ari conversion of KEY with OKURIGANA.
TEXT must contain \"▼\" followed by the stem reading and OKURIGANA, as
DDSKK leaves the buffer; point is left after OKURIGANA."
  (declare (indent 3))
  `(with-temp-buffer
     (insert ,text)
     (goto-char (point-min))
     (search-forward "▼")
     (let* ((skk-henkan-key ,key)
            (skk-henkan-okurigana ,okurigana)
            (skk-okuri-char (substring ,key -1))
            (skk-henkan-list nil)
            (skk-henkan-start-point (point-marker))
            (skk-henkan-end-point (progn (forward-char (1- (length ,key))) (point-marker))))
       (forward-char (length ,okurigana))
       ,@body)))

(ert-deftest skk-zenz-test-right-context-skips-okurigana ()
  (skk-zenz-test--with-okuri-henkan "左▼かく右です\n次" "かk" "く"
    (let ((skk-zenz-context-length 40))
      (should (equal (skk-zenz--right-context) "く右です"))
      (should (equal (skk-zenz--right-context 1) "右です"))
      (should (equal (skk-zenz--right-context 10) "")))))

(ert-deftest skk-zenz-test-rerank-okuri-ari ()
  (let ((log (make-temp-file "skk-zenz-log")))
    (unwind-protect
        (skk-zenz-test--with-server (list (concat "FAKE_ZENZ_LOG=" log))
          (skk-zenz-test--with-okuri-henkan "左▼かく右" "かk" "く"
            (let ((skk-zenz-rerank-method 'promote)
                  (skk-zenz-rerank-timeout 3.0))
              ;; Stems are scored with the okurigana and returned without it.
              (should (equal (skk-zenz-rerank-search '('("描1" "書9;注釈")))
                             '("書9;注釈" "描1")))))
          (with-temp-buffer
            (let ((coding-system-for-read 'utf-8-unix))
              (insert-file-contents log))
            (should (equal (buffer-string) "かく|左|描1く|書9く\n"))))
      (delete-file log))))

(ert-deftest skk-zenz-test-rerank-failures-keep-dictionary-order ()
  (skk-zenz-test--with-server nil
    (let ((skk-zenz-rerank-timeout 0.2)
          (words '("甲1" "乙9")))
      ;; Timeout, error response, and ineligible readings.
      (dolist (key '("おそい" "えらー" "abc"))
        (skk-zenz-test--with-henkan (concat "▼" key) key
          (should (equal (skk-zenz-rerank-search `(',words)) words))))
      (skk-zenz-test--with-henkan "▼かな" "かな"
        (let ((skk-okuri-char "k"))
          (should (equal (skk-zenz-rerank-search `(',words)) words)))))))

(ert-deftest skk-zenz-test-rerank-learn ()
  (skk-zenz-test--with-server nil
    (skk-zenz-test--with-henkan "▼かな" "かな"
      (let ((skk-zenz-rerank-method 'promote)
            (skk-zenz-rerank-threshold 1.0)
            (skk-zenz-rerank-timeout 3.0)
            (skk-zenz-rerank-learn t)
            (rerank (lambda (&rest words) (skk-zenz-rerank-search `(',words)))))
        ;; 乙5 is promoted; raw scores are recorded for the choice.
        (should (equal (funcall rerank "甲1;注釈" "乙5" "丙3") '("乙5" "甲1;注釈" "丙3")))
        (should (equal skk-zenz--last-rerank
                       '("かな" "乙5" (("甲1" . 1.0) ("乙5" . 5.0) ("丙3" . 3.0)))))
        ;; Confirming 甲1 against the rerank stores the gap to the best.
        (skk-zenz--learn-choice "かな" "甲1")
        (should (equal (gethash "かな" skk-zenz--boosts) '("甲1" . 4.0)))
        ;; With the gap added, 甲1 ties 乙5 and keeps its place.
        (should (equal (funcall rerank "甲1;注釈" "乙5" "丙3") '("甲1;注釈" "乙5" "丙3")))
        (should (equal (cadr skk-zenz--last-rerank) "甲1"))
        ;; Confirming the first candidate changes nothing.
        (skk-zenz--learn-choice "かな" "甲1")
        (should (equal (gethash "かな" skk-zenz--boosts) '("甲1" . 4.0)))
        ;; A context that favors 乙 more still overturns it.
        (should (equal (funcall rerank "甲1" "乙9") '("乙9" "甲1")))
        (skk-zenz--learn-choice "かな" "乙9")
        (should (equal (gethash "かな" skk-zenz--boosts) '("甲1" . 4.0)))
        ;; Overriding again stores the new, larger raw gap.
        (skk-zenz--learn-choice "かな" "甲1")
        (should (equal (gethash "かな" skk-zenz--boosts) '("甲1" . 8.0)))
        ;; Another candidate replaces it, and only one word is kept.
        (should (equal (funcall rerank "甲1" "乙5" "丙3") '("甲1" "乙5" "丙3")))
        (skk-zenz--learn-choice "かな" "丙3")
        (should (equal (gethash "かな" skk-zenz--boosts) '("丙3" . 2.0)))
        ;; zenz's best or an unscored word forgets the boost.
        (puthash "かな" '("甲1" . 9.0) skk-zenz--boosts)
        (should (equal (funcall rerank "甲1" "乙5" "丙3") '("甲1" "乙5" "丙3")))
        (skk-zenz--learn-choice "かな" "乙5")
        (should-not (gethash "かな" skk-zenz--boosts))
        (puthash "かな" '("甲1" . 9.0) skk-zenz--boosts)
        (funcall rerank "甲1" "乙5" "(lisp)")
        (skk-zenz--learn-choice "かな" "新語")
        (should-not (gethash "かな" skk-zenz--boosts))
        ;; Another reading is not compared with this rerank.
        (funcall rerank "甲1" "乙5")
        (skk-zenz--learn-choice "べつ" "甲1")
        (should-not (gethash "べつ" skk-zenz--boosts))
        ;; Disabled learning ignores stored boosts.
        (puthash "かな" '("甲1" . 9.0) skk-zenz--boosts)
        (let ((skk-zenz-rerank-learn nil))
          (should (equal (funcall rerank "甲1" "乙5") '("乙5" "甲1"))))))))

(ert-deftest skk-zenz-test-rerank-learn-okuri-ari ()
  (skk-zenz-test--with-server nil
    (skk-zenz-test--with-okuri-henkan "左▼かく右" "かk" "く"
      (let ((skk-zenz-rerank-method 'promote)
            (skk-zenz-rerank-timeout 3.0))
        ;; Boosts are kept by stem, like dictionary candidates.
        (should (equal (skk-zenz-rerank-search '('("描1" "書9"))) '("書9" "描1")))
        (skk-zenz--learn-choice "かk" "描1")
        (should (equal (gethash "かk" skk-zenz--boosts) '("描1" . 8.0)))
        (should (equal (skk-zenz-rerank-search '('("描1" "書9"))) '("描1" "書9")))))))

(ert-deftest skk-zenz-test-contextual-votes ()
  (let* ((scores '(("勇気" . 0.0) ("結希" . -8.0)))
         (profile (skk-zenz--distribution scores))
         (near (list 1 "結希" (reverse profile)))
         (far (list 2 "結希" '(("結城" . 1.0)))))
    (cl-flet ((winner (history &optional empty)
                (skk-zenz--context-winner scores '(0 0) 1
                                          (unless empty profile) history)))
      ;; Two comparable choices can overcome even an eight-point gap.
      (should (equal (winner (list near near)) "結希"))
      (should (equal (winner (make-list 32 far)) "勇気"))
      (should (equal (winner (make-list 32 near) t) "勇気"))
      (should (equal (winner (list (list 3 "削除済み" profile))) "勇気"))
      (should (equal (skk-zenz--context-pool '("勇気" "有機" "結希") (list near) 2)
                     '("勇気" "結希"))))))

(ert-deftest skk-zenz-test-contextual-requests ()
  (let ((log (make-temp-file "skk-zenz-score")))
    (unwind-protect
        (skk-zenz-test--with-server (list (concat "FAKE_ZENZ_LOG=" log))
          (let ((skk-zenz-rerank-method 'contextual)
                (skk-zenz-rerank-limit 2))
            (skk-zenz-test--with-okuri-henkan "左▼かく右" "かk" "く"
              (let ((words '("書1;注" "描9" "欠5")))
                (should (equal (skk-zenz--rerank "かk" words) '("描9" "書1;注" "欠5")))
                (pcase-let ((`(,store ,group ,profile ,_ ,_) skk-zenz--context-pending))
                  (should (equal (cdr group) '("かk" "く")))
                  (should (equal (mapcar #'car profile) '("書1" "描9")))
                  ;; The user chose a dictionary word outside the scoring window.
                  (skk-zenz--change-example store group (list '(1.0 1 1) "欠5" profile)))
                (skk-zenz--rerank "かk" words)
                (skk-zenz--rerank "かk" words)
                (let ((skk-zenz-rerank-learn nil))
                  (skk-zenz--rerank "かk" words)
                  (should-not skk-zenz--context-pending)))))
          (with-temp-buffer
            (insert-file-contents log)
            (should (equal (split-string (buffer-string) "
" t)
                           '("かく|左|書1く|描9く" "かく||書1く|描9く"
                             "かく|左|書1く|欠5く" "かく||欠5く"
                             "かく|左|書1く|欠5く" "かく|左|書1く|描9く")))))
      (delete-file log))))

(ert-deftest skk-zenz-test-contextual-partial-timeout ()
  (skk-zenz-test--with-server '("FAKE_ZENZ_SLOW_NEUTRAL=1")
    (skk-zenz-test--with-henkan "左▼かな" "かな"
      (let ((skk-zenz-rerank-method 'contextual)
            (skk-zenz-rerank-timeout 0.15)
            (skk-zenz-log-file "unused"))
        (should (equal (skk-zenz--rerank "かな" '("甲1" "乙3")) '("乙3" "甲1")))
        (should (eq 'raw (plist-get (plist-get (cdr skk-zenz--usage) :rerank) :baseline)))
        (should skk-zenz--context-pending)))))

(ert-deftest skk-zenz-test-contextual-history-file ()
  (let* ((dir (make-temp-file "skk-zenz-history" t))
         (file (expand-file-name "history" dir))
         (group '("model" "かな" ""))
         (skk-zenz--history-stores (make-hash-table :test #'equal))
         (store (skk-zenz--history-store file))
         (path (skk-zenz--history-store-file store))
         (peer (skk-zenz--make-history-store :file path :table (make-hash-table :test #'equal)))
         (a '((1.0 1 1) "甲" (("甲" . 1.0))))
         (b '((2.0 2 1) "乙" nil)))
    (unwind-protect
        (progn
          (skk-zenz--change-example store group a)
          (skk-zenz--change-example peer group b)
          (skk-zenz--save-history-store peer)
          (should (skk-zenz--flush-history))
          (should (equal (gethash group (skk-zenz--read-history path)) (list b a)))
          (skk-zenz--change-example store group (list (car a) nil nil))
          (should (skk-zenz--flush-history))
          (should (equal (gethash group (skk-zenz--read-history path)) (list b)))
          (skk-zenz--change-example store group a)
          (with-temp-file path (insert "(unknown 2 ())"))
          (should-not (skk-zenz--flush-history))
          (should (skk-zenz--history-store-pending store))
          (should (equal (with-temp-buffer (insert-file-contents path) (buffer-string))
                         "(unknown 2 ())")))
      (setf (skk-zenz--history-store-pending store) nil)
      (skk-zenz--flush-history)
      (delete-directory dir t))))

(ert-deftest skk-zenz-test-rerank-learn-file ()
  (let* ((file (make-temp-file "skk-zenz-rerank" nil ".eld"))
         (skk-zenz-rerank-learn-file file)
         (skk-zenz--boosts nil)
         (inhibit-message t))
    (unwind-protect
        (progn
          ;; An empty file gives an empty table.
          (should (hash-table-p (skk-zenz--boosts)))
          (should (zerop (hash-table-count skk-zenz--boosts)))
          (puthash "かな" '("仮名" . 2.5) skk-zenz--boosts)
          (puthash "あい" '("藍" . 1.0) skk-zenz--boosts)
          (skk-zenz--save-boosts)
          (setq skk-zenz--boosts nil)
          (should (equal (gethash "かな" (skk-zenz--boosts)) '("仮名" . 2.5)))
          (should (equal (gethash "あい" (skk-zenz--boosts)) '("藍" . 1.0)))
          ;; Malformed entries are skipped, and a broken file is reported.
          (with-temp-file file
            (insert "((\"かな\" \"仮名\" . 1.5) (\"あい\" 1 . 2) junk)"))
          (setq skk-zenz--boosts nil)
          (should (equal (hash-table-count (skk-zenz--boosts)) 1))
          (with-temp-file file (insert "(("))
          (setq skk-zenz--boosts nil)
          (should (zerop (hash-table-count (skk-zenz--boosts)))))
      (delete-file file))))

(ert-deftest skk-zenz-test-record-choice ()
  (with-temp-buffer
    (let ((skk-zenz-rerank-learn t)
          (skk-zenz-rerank-learn-file nil)
          (skk-zenz--boosts (make-hash-table :test #'equal))
          (skk-henkan-key "かな")
          (skk-henkan-mode 'active))
      ;; The annotation is removed before comparing.
      (setq skk-zenz--last-rerank '("かな" "乙5" (("甲1" . 1.0) ("乙5" . 5.0))))
      (skk-zenz--record-choice nil "甲1;注釈")
      (should (equal (gethash "かな" skk-zenz--boosts) '("甲1" . 4.0)))
      ;; The rerank is used once.
      (should-not skk-zenz--last-rerank)
      ;; Outside ▼ mode, nothing is learned.
      (clrhash skk-zenz--boosts)
      (setq skk-zenz--last-rerank '("かな" "乙5" (("甲1" . 1.0) ("乙5" . 5.0))))
      (let ((skk-henkan-mode 'on))
        (skk-zenz--record-choice nil "甲1"))
      (should (zerop (hash-table-count skk-zenz--boosts)))
      ;; A new conversion forgets the last rerank.
      (let ((skk-henkan-list nil)
            (skk-zenz--usage nil))
        (skk-zenz--reset-usage))
      (should-not skk-zenz--last-rerank))))

;;; Learning exclusion

(ert-deftest skk-zenz-test-learning ()
  (let ((skk-zenz-annotation "zenz")
        (skk-zenz-learn-fallback t)
        (skk-henkan-key "かな")
        (skk-zenz--candidates '("かな" :long ("仮名" "カナ")))
        (skk-search-excluding-word-pattern-function nil))
    (add-hook 'skk-search-excluding-word-pattern-function #'skk-zenz--exclude-word-p)
    ;; Words from long-reading candidates are never learned.
    (should-not (skk-update-jisyo-p "仮名;zenz"))
    (let ((skk-zenz-learn-fallback nil))
      (should-not (skk-update-jisyo-p "仮名;zenz")))
    ;; Same word from a dictionary (no zenz annotation) is learned.
    (should (skk-update-jisyo-p "仮名"))
    (should (skk-update-jisyo-p "仮名;辞書の注釈"))
    (should (skk-update-jisyo-p "金;zenz"))
    (let ((skk-henkan-key "べつ"))
      (should (skk-update-jisyo-p "仮名;zenz")))
    (let ((skk-zenz-annotation nil))
      (should-not (skk-update-jisyo-p "仮名"))
      (should (skk-update-jisyo-p "金")))
    ;; Words from fallback candidates are learned unless disabled.
    (let ((skk-zenz--candidates '("かな" :fallback ("仮名"))))
      (should (skk-update-jisyo-p "仮名;zenz"))
      (let ((skk-zenz-learn-fallback nil))
        (should-not (skk-update-jisyo-p "仮名;zenz"))))))

(ert-deftest skk-zenz-test-strip-annotation ()
  (let ((skk-zenz-annotation "zenz")
        (skk-henkan-key "かな")
        (skk-zenz--candidates '("かな" :fallback ("仮名"))))
    (should (equal (skk-zenz--strip-annotation '("仮名;zenz" nil)) '("仮名" nil)))
    ;; Words that did not come from zenz keep their annotation.
    (should (equal (skk-zenz--strip-annotation '("仮名;辞書" nil)) '("仮名;辞書" nil)))
    (should (equal (skk-zenz--strip-annotation '("金;zenz")) '("金;zenz")))
    (let ((skk-zenz-annotation nil))
      (should (equal (skk-zenz--strip-annotation '("仮名")) '("仮名"))))))

;;; Installation

(defconst skk-zenz-test--exec-path exec-path
  "The `exec-path' to find curl and tar with.")

(defmacro skk-zenz-test--with-install (&rest body)
  "Run BODY with empty source and install directories bound to `src' and `dir'.
Nothing is found on `exec-path', and ZENZ_MODEL is unset."
  (declare (indent 0))
  `(let* ((src (file-name-as-directory (make-temp-file "skk-zenz-src" t)))
          (dir (file-name-as-directory (make-temp-file "skk-zenz-install" t)))
          (skk-zenz--directory src)
          (skk-zenz-install-directory dir)
          (skk-zenz-server-program nil)
          (skk-zenz-model-file nil)
          (skk-zenz--installing nil)
          (skk-zenz--last-failure nil)
          (exec-path nil)
          (process-environment (cons "ZENZ_MODEL" process-environment))
          (inhibit-message t))
     (unwind-protect
         (progn ,@body)
       (delete-directory src t)
       (delete-directory dir t))))

(defun skk-zenz-test--write-server (file version)
  "Write to FILE a script that prints a hello line for VERSION on --version."
  (make-directory (file-name-directory file) t)
  (with-temp-file file
    (insert "#!/bin/sh\n"
            (format "echo '{\"hello\":\"zenz-server\",\"protocol\":%d,\"version\":\"%s\"}'\n"
                    skk-zenz-protocol-version version)))
  (set-file-modes file #o755))

(defun skk-zenz-test--sha256-file (file)
  "Write FILE.sha256 in the format of sha256sum."
  (with-temp-file (concat file ".sha256")
    (insert (skk-zenz--sha256 file) "  " (file-name-nondirectory file) "\n")))

(defun skk-zenz-test--wait (predicate)
  "Wait up to 10 seconds for PREDICATE to return non-nil."
  (let ((deadline (+ (float-time) 10)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall predicate)))

(ert-deftest skk-zenz-test-version-matches-header ()
  (require 'lisp-mnt)
  (should (equal skk-zenz-version
                 (lm-version (expand-file-name "../skk-zenz.el" skk-zenz-test--directory)))))

(ert-deftest skk-zenz-test-model-matches-makefile ()
  (let ((makefile (with-temp-buffer
                    (insert-file-contents
                     (expand-file-name "../Makefile" skk-zenz-test--directory))
                    (buffer-string))))
    (should (string-match-p (concat "^MODEL_URL [?]= " (regexp-quote skk-zenz--model-url) "$")
                            makefile))
    (should (string-match-p (concat "^MODEL_SHA256 [?]= " skk-zenz--model-sha256 "$")
                            makefile))
    (should (string-match-p (concat "^ZENZ_MODEL [?]= models/" (regexp-quote skk-zenz--model-name) "$")
                            makefile))))

(ert-deftest skk-zenz-test-server-program-order ()
  (skk-zenz-test--with-install
    (should-not (skk-zenz--server-program))
    (let ((bin (file-name-as-directory (make-temp-file "skk-zenz-bin" t))))
      (unwind-protect
          (let ((exec-path (list bin)))
            (skk-zenz-test--write-server (expand-file-name "zenz-server" bin) "0.0.1")
            (should (equal (skk-zenz--server-program) (expand-file-name "zenz-server" bin)))
            (skk-zenz-test--write-server (skk-zenz--downloaded-program) "0.0.1")
            (should (equal (skk-zenz--server-program) (skk-zenz--downloaded-program)))
            (skk-zenz-test--write-server (skk-zenz--local-program) "0.0.1")
            (should (equal (skk-zenz--server-program) (skk-zenz--local-program)))
            (let ((skk-zenz-server-program "/opt/zenz-server"))
              (should (equal (skk-zenz--server-program) "/opt/zenz-server"))))
        (delete-directory bin t)))))

(ert-deftest skk-zenz-test-model-file-order ()
  (skk-zenz-test--with-install
    (should-not (skk-zenz--model-file))
    (should-not (skk-zenz--model-available-p))
    (let ((process-environment (cons "ZENZ_MODEL=/m.gguf" process-environment)))
      (should (skk-zenz--model-available-p)))
    (write-region "" nil (skk-zenz--downloaded-model))
    (should (equal (skk-zenz--model-file) (skk-zenz--downloaded-model)))
    (let ((local (expand-file-name (concat "models/" skk-zenz--model-name) src)))
      (make-directory (file-name-directory local))
      (write-region "" nil local)
      (should (equal (skk-zenz--model-file) local)))
    (let ((skk-zenz-model-file "/m.gguf"))
      (should (equal (skk-zenz--model-file) "/m.gguf")))))

(ert-deftest skk-zenz-test-server-needed ()
  (skk-zenz-test--with-install
    (should (skk-zenz--server-needed-p))
    (skk-zenz-test--write-server (skk-zenz--downloaded-program) skk-zenz-version)
    (should-not (skk-zenz--server-needed-p))
    (skk-zenz-test--write-server (skk-zenz--downloaded-program) "0.0.1")
    (should (skk-zenz--server-needed-p))
    ;; A server the user chose or built is not replaced.
    (let ((skk-zenz-server-program (skk-zenz--downloaded-program)))
      (should-not (skk-zenz--server-needed-p)))
    (skk-zenz-test--write-server (skk-zenz--local-program) "0.0.1")
    (should-not (skk-zenz--server-needed-p))))

(ert-deftest skk-zenz-test-server-url ()
  (let ((system-type 'gnu/linux)
        (system-configuration "aarch64-unknown-linux-gnu"))
    (should (equal (skk-zenz--server-url)
                   (format "https://github.com/nekomimist/skk-zenz/releases/download/v%s/zenz-server-v%s-linux-arm64.tar.gz"
                           skk-zenz-version skk-zenz-version))))
  (let ((system-type 'gnu/linux)
        (system-configuration "x86_64-pc-linux-gnu"))
    (should (equal (skk-zenz--platform) "linux-amd64")))
  (let ((system-type 'darwin)
        (system-configuration "aarch64-apple-darwin23"))
    (should-not (skk-zenz--platform))))

(ert-deftest skk-zenz-test-download ()
  (skip-unless (executable-find "curl"))
  (skk-zenz-test--with-install
    (let ((exec-path skk-zenz-test--exec-path)
          (source (expand-file-name "source" dir))
          (target (expand-file-name "target" dir))
          (result 'pending))
      (write-region "data" nil source)
      (skk-zenz--download (concat "file://" source) target
                          (lambda (err) (setq result err)))
      (should (skk-zenz-test--wait (lambda () (not (eq result 'pending)))))
      (should-not result)
      (should (equal (with-temp-buffer (insert-file-contents target) (buffer-string)) "data"))
      (setq result 'pending)
      (skk-zenz--download (concat "file://" source ".missing") target
                          (lambda (err) (setq result err)))
      (should (skk-zenz-test--wait (lambda () (not (eq result 'pending)))))
      (should (string-match-p "cannot download" result)))))

(defmacro skk-zenz-test--with-release (&rest body)
  "Run BODY with downloads served from a fake release in `release'.
`release' holds the server archive with its .sha256 and the model; the
model's SHA-256 is bound to match."
  (declare (indent 0))
  `(skk-zenz-test--with-install
     (let* ((exec-path skk-zenz-test--exec-path)
            (release (file-name-as-directory (make-temp-file "skk-zenz-release" t)))
            (archive (expand-file-name (file-name-nondirectory (skk-zenz--server-url))
                                       release))
            (model (expand-file-name "model" release))
            (skk-zenz--model-sha256 nil))
       (unwind-protect
           (progn
             (let ((stage (expand-file-name "stage" release)))
               (skk-zenz-test--write-server (expand-file-name "zenz-server" stage)
                                            skk-zenz-version)
               (write-region "license" nil (expand-file-name "LICENSE" stage))
               (call-process "tar" nil nil nil "-czf" archive "-C" stage
                             "zenz-server" "LICENSE"))
             (skk-zenz-test--sha256-file archive)
             (write-region "model" nil model)
             (setq skk-zenz--model-sha256 (skk-zenz--sha256 model))
             (cl-letf (((symbol-function 'skk-zenz--download)
                        (lambda (url file callback)
                          (let ((source (if (equal url skk-zenz--model-url)
                                            model
                                          (expand-file-name (file-name-nondirectory url)
                                                            release))))
                            (if (file-exists-p source)
                                (progn (copy-file source file t)
                                       (funcall callback nil))
                              (funcall callback (format "cannot download %s" url)))))))
               ,@body))
         (delete-directory release t)))))

(ert-deftest skk-zenz-test-install ()
  (let ((system-type 'gnu/linux)
        (system-configuration "x86_64-pc-linux-gnu"))
    (skk-zenz-test--with-release
      (skk-zenz-install)
      (should-not skk-zenz--installing)
      (should (file-executable-p (skk-zenz--downloaded-program)))
      (should (file-exists-p (expand-file-name "LICENSE" dir)))
      (should (equal (skk-zenz--model-file) (skk-zenz--downloaded-model)))
      (should-not (skk-zenz--server-needed-p))
      ;; Only the installed files are left.
      (should (equal (directory-files dir nil directory-files-no-dot-files-regexp)
                     (sort (list "LICENSE" skk-zenz--model-name "zenz-server") #'string<))))))

(ert-deftest skk-zenz-test-install-checksum-mismatch ()
  (let ((system-type 'gnu/linux)
        (system-configuration "x86_64-pc-linux-gnu"))
    (skk-zenz-test--with-release
      (with-temp-file (concat archive ".sha256")
        (insert (make-string 64 ?0) "  x\n"))
      (let (messages)
        (cl-letf (((symbol-function 'message)
                   (lambda (format-string &rest args)
                     (push (apply #'format format-string args) messages))))
          (skk-zenz-install))
        (should (string-match-p "Checksum mismatch" (car messages))))
      (should-not skk-zenz--installing)
      (should-not (directory-files dir nil directory-files-no-dot-files-regexp)))))

(ert-deftest skk-zenz-test-install-model-only ()
  (skk-zenz-test--with-release
    (skk-zenz-test--write-server (skk-zenz--downloaded-program) skk-zenz-version)
    (let ((skk-zenz-auto-install t)
          (skk-zenz--install-checked nil)
          (noninteractive nil))
      (skk-zenz--check-install)
      (should skk-zenz--install-checked)
      (should (equal (skk-zenz--model-file) (skk-zenz--downloaded-model)))
      ;; It runs once per session.
      (delete-file (skk-zenz--downloaded-model))
      (skk-zenz--check-install)
      (should-not (skk-zenz--model-file)))))

(ert-deftest skk-zenz-test-check-install-declined ()
  (skk-zenz-test--with-install
    (let ((skk-zenz-auto-install 'ask)
          (skk-zenz--install-checked nil)
          (noninteractive nil)
          prompt)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (p) (setq prompt p) nil))
                ((symbol-function 'skk-zenz--run-install)
                 (lambda (&rest _) (error "Should not install"))))
        (skk-zenz--check-install))
      (should (string-match-p "zenz-server and the zenz model" prompt)))))

(ert-deftest skk-zenz-test-missing-install ()
  (skk-zenz-test--with-install
    (let ((skk-zenz-model-file "/m.gguf"))
      (should-not (skk-zenz--ensure-process))
      (should skk-zenz--last-failure))
    (setq skk-zenz--last-failure nil)
    (let ((skk-zenz-server-program "/bin/true"))
      (should-not (skk-zenz--ensure-process))
      (should skk-zenz--last-failure))
    ;; No failure is recorded while a download runs.
    (setq skk-zenz--last-failure nil)
    (let ((skk-zenz--installing t))
      (should-not (skk-zenz--ensure-process))
      (should-not skk-zenz--last-failure))))

;;; Minor mode

(ert-deftest skk-zenz-test-mode-installs-and-removes ()
  (let ((skk-search-prog-list '((skk-search-jisyo-file skk-jisyo 0 t)))
        (skk-search-excluding-word-pattern-function nil)
        (skk-zenz-mode nil))
    (skk-zenz-mode 1)
    (unwind-protect
        (progn
          (should (equal (car skk-search-prog-list) skk-zenz--long-form))
          (should (equal (car (last skk-search-prog-list)) skk-zenz--fallback-form))
          (should (memq #'skk-zenz--exclude-word-p
                        skk-search-excluding-word-pattern-function))
          (should (advice-member-p #'skk-zenz--strip-annotation 'skk-update-jisyo))
          (should (advice-member-p #'skk-zenz--record-choice 'skk-kakutei))
          (should (memq #'skk-zenz--check-install skk-mode-hook))
          ;; Enabling twice does not add duplicates.
          (skk-zenz-mode 1)
          (should (= (length skk-search-prog-list) 3)))
      (skk-zenz-mode -1))
    (should (equal skk-search-prog-list '((skk-search-jisyo-file skk-jisyo 0 t))))
    (should-not (memq #'skk-zenz--exclude-word-p
                      skk-search-excluding-word-pattern-function))
    (should-not (advice-member-p #'skk-zenz--strip-annotation 'skk-update-jisyo))
    (should-not (advice-member-p #'skk-zenz--record-choice 'skk-kakutei))
    (should-not (memq #'skk-zenz--check-install skk-mode-hook))))

(ert-deftest skk-zenz-test-mode-wraps-dictionaries ()
  (let* ((jisyo '(skk-search-jisyo-file skk-jisyo 0 t))
         (large '(skk-search-jisyo-file skk-large-jisyo 10000))
         (server '(skk-search-server skk-aux-large-jisyo 10000))
         (original (list '(skk-search-kakutei-jisyo-file skk-kakutei-jisyo 10000 t)
                         jisyo large server '(skk-search-katakana-maybe) jisyo))
         (skk-search-prog-list original)
         (skk-search-excluding-word-pattern-function nil)
         (skk-zenz-rerank t)
         (skk-zenz-mode nil))
    (skk-zenz-mode 1)
    (unwind-protect
        (progn
          ;; Only the first run of dictionary programs is merged.
          (should (equal skk-search-prog-list
                         (list skk-zenz--long-form
                               '(skk-search-kakutei-jisyo-file skk-kakutei-jisyo 10000 t)
                               `(skk-zenz-rerank-search '(,jisyo ,large ,server))
                               '(skk-search-katakana-maybe)
                               jisyo
                               skk-zenz--fallback-form)))
          (skk-zenz-mode 1)
          (should (= (length skk-search-prog-list) 6)))
      (skk-zenz-mode -1))
    (should (equal skk-search-prog-list original))
    ;; Without `skk-zenz-rerank', dictionaries are left alone.
    (let ((skk-zenz-rerank nil))
      (skk-zenz-mode 1)
      (unwind-protect
          (should (member jisyo skk-search-prog-list))
        (skk-zenz-mode -1)))))

;;; SKK integration

(defun skk-zenz-test--type (prefix keys)
  "Insert PREFIX, type KEYS in SKK mode, and confirm the candidate.
Return (BUFFER-TEXT HENKAN-LIST) with the list as it was before confirming."
  (let ((buffer (generate-new-buffer "*skk-zenz-test*")))
    (unwind-protect
        (progn
          (switch-to-buffer buffer)
          (insert prefix)
          (skk-mode 1)
          (execute-kbd-macro (kbd keys))
          ;; DDSKK's learning may modify the list in place.
          (let ((henkan-list (copy-sequence skk-henkan-list)))
            (skk-kakutei)
            (list (buffer-string) henkan-list)))
      (kill-buffer buffer))))

(defun skk-zenz-test--read-log (file)
  "Return the usage records in FILE as alists."
  (with-temp-buffer
    (insert-file-contents file)
    (mapcar (lambda (line)
              (json-parse-string line :object-type 'alist :array-type 'list
                                 :null-object nil))
            (split-string (buffer-string) "\n" t))))

(defun skk-zenz-test--fields (record keys)
  "Return the values of KEYS in usage RECORD."
  (mapcar (lambda (key) (alist-get key record)) keys))

(ert-deftest skk-zenz-test-contextual-log-scores ()
  (let* ((dir (make-temp-file "skk-zenz-trace" t))
         (user-emacs-directory dir)
         (file (expand-file-name "skk-zenz-contextual.jsonl" dir)))
    (unwind-protect
        (skk-zenz-test--with-server nil
          (let ((skk-zenz-rerank-method 'contextual)
                (skk-zenz-rerank-learn nil)
                (skk-zenz-log-file nil)
                (skk-zenz-contextual-log-file nil)
                (words '("書1;注釈" "描9")))
            (skk-zenz-test--with-okuri-henkan "前置文▼かく後置文" "かk" "く"
              (skk-zenz--rerank "かk" words)
              (should-not (file-exists-p file))
              (setq skk-zenz-contextual-log-file t)
              (dotimes (_ 2) (skk-zenz--rerank "かk" words))
              (let ((skk-zenz-rerank-method 'promote))
                (skk-zenz--rerank "かk" words))
              (pcase-let ((`(,a ,b) (skk-zenz-test--read-log file)))
                (should (equal (skk-zenz-test--fields a '(version key okurigana context
                                                          learn dictionary status top top_index))
                               '(1 "かk" "く" t :false ("書1" "描9") "ok" "描9" 1)))
                (should (stringp (alist-get 'model a)))
                (should-not (equal (alist-get 'id a) (alist-get 'id b)))
                (dolist (record (list a b))
                  (should (equal (mapcar (lambda (c) (skk-zenz-test--fields c '(word z z0)))
                                         (alist-get 'candidates record))
                                 '(("書1" 1.0 1.0) ("描9" 9.0 9.0))))))
              (should (length= (skk-zenz-test--read-log file) 2))
              (should (= 0 (logand #o077 (file-modes file))))
              (with-temp-buffer
                (insert-file-contents file)
                (should-not (string-match-p "前置文\\|後置文\\|注釈" (buffer-string)))))))
      (delete-directory dir t))))

(ert-deftest skk-zenz-test-contextual-log-failures ()
  (let* ((dir (make-temp-file "skk-zenz-trace" t))
         (skk-zenz-contextual-log-file (expand-file-name "sub/trace.jsonl" dir))
         (skk-zenz-rerank-method 'contextual)
         (words '("甲1" "乙9")))
    (unwind-protect
        (skk-zenz-test--with-server '("FAKE_ZENZ_SLOW_NEUTRAL=1")
          (skk-zenz-test--with-henkan "左▼かな" "かな"
            (cl-letf (((symbol-function 'skk-zenz--ensure-process) #'ignore))
              (should (equal (skk-zenz--rerank "かな" words) words)))
            (let ((skk-zenz-rerank-timeout 0.15))
              (should (equal (skk-zenz--rerank "かな" words) (reverse words))))
            (pcase-let ((`(,unavailable ,raw) (skk-zenz-test--read-log skk-zenz-contextual-log-file)))
              (should (equal (alist-get 'status unavailable) "unavailable"))
              (should (equal (alist-get 'status raw) "raw"))
              (should (equal (skk-zenz-test--fields (car (alist-get 'candidates raw)) '(z z0))
                             '(1.0 nil))))
            ;; An unwritable destination does not change the ranking.
            (skk-zenz-stop)
            (let ((skk-zenz-contextual-log-file dir))
              (should (equal (skk-zenz--rerank "かな" words) (reverse words)))
              (should-not (nth 4 skk-zenz--context-pending)))))
      (delete-directory dir t))))

(ert-deftest skk-zenz-test-contextual-log-without-learning ()
  (let* ((dir (make-temp-file "skk-zenz-trace" t))
         (file (expand-file-name "trace.jsonl" dir))
         (skk-zenz-contextual-log-file file)
         (skk-zenz-rerank-method 'contextual)
         (skk-zenz-rerank-learn nil)
         (skk-henkan-mode 'active)
         (skk-kakutei-count 0)
         (words '("甲1" "乙9")))
    (unwind-protect
        (skk-zenz-test--with-server nil
          (skk-zenz-test--with-henkan "▼かな" "かな"
            (let ((skk-henkan-okurigana nil)
                  (skk-last-henkan-data nil))
              (skk-zenz--rerank "かな" words)
              (skk-zenz--context-confirm #'skk-kakutei-initialize "乙9")
              ;; An aborted undo leaves the confirmation in the trace.
              (should-error (skk-zenz--context-undo (lambda () (error "Abort"))))
              (skk-zenz--context-undo #'ignore)
              (pcase-let ((`(,rank ,confirm ,undo) (skk-zenz-test--read-log file)))
                (should (eq (alist-get 'context rank) :false))
                (should (equal (skk-zenz-test--fields confirm '(event word example))
                               '("confirm" "乙9" nil)))
                (should (equal (alist-get 'event undo) "undo"))
                (should (equal (alist-get 'id rank) (alist-get 'id undo))))
              ;; Stop collecting between ranking and confirmation.
              (setq skk-henkan-mode 'active skk-henkan-key "かな")
              (skk-zenz--rerank "かな" words)
              (let ((skk-zenz-contextual-log-file nil))
                (skk-zenz--context-confirm #'skk-kakutei-initialize "甲1"))
              (should (length= (skk-zenz-test--read-log file) 4)))))
      (delete-directory dir t))))

(ert-deftest skk-zenz-test-usage-record-registered ()
  (skk-zenz-test--with-henkan "▼とうろく" "とうろく"
    (let ((skk-zenz-log-file "unused")
          (skk-henkan-okurigana nil)
          (skk-henkan-count 0)
          (skk-zenz--candidates nil)
          (skk-zenz--usage nil))
      (should (equal (skk-zenz--note-registration "登録") "登録"))
      (let ((record (skk-zenz--usage-record "登録")))
        (should (equal (skk-zenz-test--fields record '(key okurigana word source))
                       '("とうろく" "" "登録" "registered")))
        (should-not (alist-get 'zenz record)))
      ;; Data for another reading is not used.
      (let ((skk-henkan-key "べつ"))
        (should (equal (alist-get 'source (skk-zenz--usage-record "登録"))
                       "dictionary"))))))

(ert-deftest skk-zenz-test-usage-off ()
  (skk-zenz-test--with-henkan "▼かな" "かな"
    (let ((skk-zenz-log-file nil)
          (skk-zenz--usage nil))
      (skk-zenz--note "かな" :registered "仮名")
      (should-not skk-zenz--usage))))

(ert-deftest skk-zenz-test-skk-integration ()
  (skip-unless (fboundp 'skk-cus-setup))
  (let* ((dir (make-temp-file "skk-zenz-test" t))
         (skk-user-directory dir)
         (skk-kakutei-count 0)
         (skk-jisyo (expand-file-name "jisyo" dir))
         (skk-backup-jisyo (expand-file-name "jisyo.bak" dir))
         (skk-record-file (expand-file-name "record" dir))
         (skk-init-file (expand-file-name "init" dir))
         (skk-large-jisyo (expand-file-name "L.jisyo" dir))
         (skk-jisyo-code 'utf-8)
         (skk-show-annotation nil)
         (skk-show-inline nil)
         (skk-show-tooltip nil)
         (skk-egg-like-newline t))
    (with-temp-file skk-large-jisyo
      (insert ";; okuri-ari entries.\n"
              "かk /描1/書9/\n"
              ";; okuri-nasi entries.\n"
              "かいとう /回答1/解答9/\nきしゃ /汽車/\n"))
    ;; DDSKK pauses to announce files it creates, so create them up front.
    (dolist (file (list skk-jisyo skk-record-file))
      (write-region "" nil file))
    (unwind-protect
        (skk-zenz-test--with-server nil
          (let ((skk-search-prog-list
                 (list skk-zenz--long-form
                       '(skk-search-jisyo-file skk-jisyo 0 t)
                       '(skk-search-jisyo-file skk-large-jisyo 10000)
                       skk-zenz--fallback-form))
                (skk-search-excluding-word-pattern-function
                 (list #'skk-zenz--exclude-word-p))
                (skk-zenz-learn-fallback t)
                (skk-zenz-log-file (expand-file-name "usage.jsonl" dir)))
            (advice-add 'skk-update-jisyo :filter-args #'skk-zenz--strip-annotation)
            (advice-add 'skk-henkan :before #'skk-zenz--reset-usage)
            (advice-add 'skk-kakutei :before #'skk-zenz--log-confirmation)
            (advice-add 'skk-kakutei :before #'skk-zenz--record-choice)
            ;; Dictionary hit: zenz is not consulted.
            (should (equal (skk-zenz-test--type "" "K i s h a SPC")
                           '("汽車" ("汽車"))))
            ;; Past the dictionary candidates, zenz candidates follow.
            (should (equal (car (skk-zenz-test--type "" "K i s h a SPC SPC"))
                           "きしゃ-1"))
            ;; Dictionary miss: context comes from the buffer, without ▼.
            (should (equal (skk-zenz-test--type "左" "B u n m y a k u SPC")
                           '("左左|" ("左|;zenz"))))
            ;; Long reading: zenz first.
            (should (equal (car (cadr (skk-zenz-test--type
                                       "" "K y o u h a i i t e n k i d e s u n e SPC")))
                           "きょうはいいてんきですね-1;zenz"))
            ;; Dictionary and fallback words were learned, without the zenz
            ;; annotation; the long-reading word was not.
            ;; Reranking merges the dictionaries and promotes 解答9.
            (let ((skk-search-prog-list
                   (list `(skk-zenz-rerank-search
                           '((skk-search-jisyo-file skk-jisyo 0 t)
                             (skk-search-jisyo-file skk-large-jisyo 10000)))
                         skk-zenz--fallback-form))
                  (skk-zenz-rerank-method 'promote)
                  (skk-zenz-rerank-timeout 3.0))
              (should (equal (skk-zenz-test--type "" "K a i t o u SPC")
                             '("解答9" ("解答9" "回答1"))))
              ;; Okuri-ari: the stem 書9 is promoted, the okurigana kept.
              (should (equal (skk-zenz-test--type "" "K a K u")
                             '("書9く" ("書9" "描1"))))
              ;; Confirming 回答1 against zenz keeps it first next time,
              ;; although SKK's learning alone would see 解答9 promoted.
              (should (equal (skk-zenz-test--type "" "K a i t o u SPC SPC")
                             '("回答1" ("解答9" "回答1"))))
              (should (equal (gethash "かいとう" skk-zenz--boosts) '("回答1" . 8.0)))
              (should (equal (skk-zenz-test--type "" "K a i t o u SPC")
                             '("回答1" ("回答1" "解答9")))))
            (let ((jisyo (with-current-buffer (skk-get-jisyo-buffer skk-jisyo 'nomsg)
                           (buffer-string))))
              (should (string-match-p "^きしゃ /きしゃ-1/汽車/$" jisyo))
              (should (string-match-p "^かいとう /回答1/解答9/$" jisyo))
              (should (string-match-p "^ぶんみゃく /左|/$" jisyo))
              (should-not (string-match-p "zenz\\|てんき" jisyo)))
            ;; One usage record per confirmation.
            (pcase-let ((`(,kisha ,kisha-zenz ,bunmyaku ,long ,kaitou ,kaku ,_ ,boosted)
                         (skk-zenz-test--read-log skk-zenz-log-file)))
              (should (equal (skk-zenz-test--fields kisha '(key word index source))
                             '("きしゃ" "汽車" 0 "dictionary")))
              (should-not (alist-get 'zenz kisha))
              (should (equal (skk-zenz-test--fields kisha-zenz '(word index source))
                             '("きしゃ-1" 1 "zenz-fallback")))
              (should (equal (skk-zenz-test--fields (alist-get 'zenz kisha-zenz)
                                                    '(trigger status rank dropped))
                             '("fallback" "ok" 0 0)))
              (should (equal (alist-get 'source bunmyaku) "zenz-fallback"))
              (should (equal (skk-zenz-test--fields long '(source index))
                             '("zenz-long" 0)))
              (should (equal (length (alist-get 'candidates (alist-get 'zenz long))) 5))
              (should (equal (skk-zenz-test--fields kaitou '(word source)) '("解答9" "dictionary")))
              (should (equal (skk-zenz-test--fields (alist-get 'rerank kaitou)
                                                    '(status count rank-before rank-after top))
                             '("ok" 2 1 0 ("解答9" "回答1"))))
              (should (equal (skk-zenz-test--fields kaku '(key okurigana word))
                             '("かk" "く" "書9")))
              (should (equal (skk-zenz-test--fields (alist-get 'rerank kaku)
                                                    '(rank-before rank-after))
                             '(1 0)))
              (should-not (alist-get 'boost (alist-get 'rerank kaitou)))
              (should (equal (skk-zenz-test--fields (alist-get 'rerank boosted)
                                                    '(boost rank-before rank-after))
                             '("回答1" 0 0))))))
      (advice-remove 'skk-update-jisyo #'skk-zenz--strip-annotation)
      (advice-remove 'skk-henkan #'skk-zenz--reset-usage)
      (advice-remove 'skk-kakutei #'skk-zenz--log-confirmation)
      (advice-remove 'skk-kakutei #'skk-zenz--record-choice)
      (when-let* ((buffer (skk-get-jisyo-buffer skk-jisyo 'nomsg)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory dir t))))

(ert-deftest skk-zenz-test-contextual-skk-confirm-and-undo ()
  (skip-unless (fboundp 'skk-cus-setup))
  (let* ((dir (make-temp-file "skk-zenz-contextual" t))
         (skk-user-directory dir)
         (skk-init-file (expand-file-name "init" dir))
         (skk-jisyo (expand-file-name "jisyo" dir))
         (skk-backup-jisyo (expand-file-name "backup" dir))
         (skk-record-file (expand-file-name "record" dir))
         (skk-zenz-contextual-log-file (expand-file-name "trace.jsonl" dir))
         (skk-kakutei-count 0)
         (skk-jisyo-code 'utf-8)
         (skk-show-annotation nil)
         (skk-show-inline nil)
         (skk-show-tooltip nil)
         (skk-egg-like-newline t)
         (buf (generate-new-buffer "*contextual-confirm*")))
    (dolist (file (list skk-jisyo skk-record-file)) (write-region "" nil file))
    (unwind-protect
        (skk-zenz-test--with-server nil
          (let ((skk-search-prog-list '((skk-zenz-rerank-search '('("名1" "名2" "名3")))))
                (skk-zenz-min-length nil)
                (skk-zenz-rerank t)
                (skk-zenz-rerank-method 'contextual)
                (skk-zenz-rerank-limit 2)
                (skk-zenz-auto-install nil))
            (unwind-protect
                (progn
                  (skk-zenz-mode 1)
                  (switch-to-buffer buf)
                  (skk-mode 1)
                  (insert "担当は")
                  (execute-kbd-macro (kbd "K a n a SPC SPC SPC"))
                  (let* ((store (car skk-zenz--context-pending))
                         (group (cadr skk-zenz--context-pending)))
                    (should store)
                    (skk-kakutei)
                    (should (equal (mapcar #'cadr (gethash group (skk-zenz--history-store-table store)))
                                   '("名3")))
                    (skk-undo-kakutei)
                    (should-not (gethash group (skk-zenz--history-store-table store)))
                    (should skk-zenz--context-pending)
                    (skk-kakutei)
                    (let ((history (gethash group (skk-zenz--history-store-table store))))
                      (should (length= history 1))
                      (should-not (equal (cadar history) "名3")))
                    ;; Confirming again outside a conversion creates no event.
                    (skk-kakutei)
                    (execute-kbd-macro (kbd "K a n a SPC"))
                    (should (length= (gethash group (skk-zenz--history-store-table store)) 1))
                    (let ((top (skk-get-current-candidate 'noconv)))
                      (skk-kakutei)
                      (let ((history (gethash group (skk-zenz--history-store-table store))))
                        (should (length= history 2))
                        (should (equal (cadar history) top))))
                    (let ((events (skk-zenz-test--read-log skk-zenz-contextual-log-file)))
                      (should (equal (mapcar (lambda (e) (alist-get 'event e)) events)
                                     '("rank" "confirm" "rank" "undo" "confirm" "rank" "confirm")))
                      (pcase-let ((`(,a ,ac ,b ,undo ,bc ,c ,cc) events))
                        (should (equal (skk-zenz-test--fields ac '(word index)) '("名3" 2)))
                        (dolist (pair (list (list a ac) (list a undo) (list b bc) (list c cc)))
                          (should (apply #'equal (mapcar (lambda (e) (alist-get 'id e)) pair))))
                        (should-not (alist-get 'history b))
                        (should (equal (alist-get 'history c) (list (alist-get 'example bc))))
                        (should (equal (alist-get 'word cc) (alist-get 'top c)))))))
              (skk-zenz-mode -1))))
      (kill-buffer buf)
      (when-let* ((buffer (skk-get-jisyo-buffer skk-jisyo 'nomsg)))
        (with-current-buffer buffer (set-buffer-modified-p nil))
        (kill-buffer buffer))
      (delete-directory dir t))))

;;; Real server (opt-in)

(ert-deftest skk-zenz-test-real-server ()
  :tags '(model)
  (let ((program (expand-file-name "../build/zenz-server" skk-zenz-test--directory))
        (model (getenv "ZENZ_MODEL")))
    (skip-unless (and (file-executable-p program) model (file-readable-p model)))
    (skk-zenz-test--with-server nil
      (let ((skk-zenz-server-program program)
            (skk-zenz-server-args nil)
            (skk-zenz-model-file model))
        (should (equal (car (skk-zenz-test--search "かいとう" :fallback "試験問題の▼かいとう"))
                       "解答;zenz"))
        (should (equal (car (skk-zenz-test--search "かいとう" :fallback
                                                   "冷凍食品を電子レンジで▼かいとう"))
                       "解凍;zenz"))
        (skk-zenz-test--with-henkan "試験問題の▼かいとう" "かいとう"
          (let ((skk-zenz-rerank-method 'promote)
                (skk-zenz-rerank-timeout 3.0))
            (should (equal (skk-zenz-rerank-search '('("回答" "解凍" "解答")))
                           '("解答" "回答" "解凍")))))
        (skk-zenz-test--with-okuri-henkan "絵を▼かく" "かk" "く"
          (let ((skk-zenz-rerank-method 'promote)
                (skk-zenz-rerank-timeout 3.0))
            (should (equal (skk-zenz-rerank-search '('("書" "描" "欠")))
                           '("描" "書" "欠")))))))))

;;; skk-zenz-test.el ends here
