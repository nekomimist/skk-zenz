;;; skk-zenz-contextual.el --- Contextual dictionary ranking for skk-zenz -*- lexical-binding: t -*-

;; SPDX-License-Identifier: MIT

;;; Commentary:

;; Pure ranking and the bounded confirmation history used by skk-zenz.
;; A history key includes the scoring model, DDSKK key and actual okurigana.
;; Each example holds (ID WORD PROFILE).  PROFILE is a distribution over
;; dictionary texts, computed before applying any preference or history.

;;; Code:

(require 'cl-lib)
(require 'seq)

(defun skk-zenz--context-pool (words history limit)
  "Select up to LIMIT distinct dictionary WORDS to score using HISTORY.
Keep the dictionary head, then reserve slots for recent confirmed words.
Return the selected texts in dictionary order, including for ties."
  (let* ((recent (mapcar #'cadr history))
         (selected (seq-take (delete-dups
                              (append (list (car words))
                                      (seq-filter (lambda (w) (member w words)) recent)
                                      (copy-sequence words)))
                             (min limit 64))))
    (seq-filter (lambda (word) (member word selected)) words)))

(defun skk-zenz--distribution (scores)
  "Normalize the finite log SCORES, an alist keyed by candidate text."
  (let ((peak (apply #'max (mapcar #'cdr scores)))
        (sum 0.0))
    (let ((weights (mapcar (lambda (pair)
                             (let ((weight (exp (- (cdr pair) peak))))
                               (cl-incf sum weight)
                               (cons (car pair) weight)))
                           scores)))
      (dolist (pair weights)
        (setcdr pair (/ (cdr pair) sum)))
      weights)))

(defun skk-zenz--profile-distance (a b)
  "Return the total variation distance between distributions A and B.
A missing context is always distant.  A missing text has zero mass."
  ;; For normalized distributions TV = 1 - sum(min(a, b)).
  (if (and a b)
      (- 1.0 (cl-loop for (word . p) in a
                      sum (min p (or (cdr (assoc word b)) 0.0))))
    1.0))

(defun skk-zenz--context-winner (scores neutral threshold profile history)
  "Choose a text using SCORES, NEUTRAL scores, THRESHOLD, PROFILE and HISTORY.
SCORES is in dictionary order, with the dictionary head first.  NEUTRAL
contains the matching finite scores without context in the same order."
  (let* ((head (caar scores))
         (base (cl-mapcar (lambda (pair empty)
                            (cons (car pair) (+ (- (cdr pair) (* 0.5 empty))
                                                (if (equal (car pair) head) threshold 0))))
                          scores neutral))
         (votes (skk-zenz--distribution base))
         near far)
    (dolist (vote votes)
      (setcdr vote (* 2 (cdr vote))))
    (pcase-dolist (`(,_ ,word ,previous) history)
      (when-let* ((vote (assoc word votes)))
        (let ((distance (skk-zenz--profile-distance profile previous)))
          (if (<= distance 0.25)
              (push (cons distance vote) near)
            (push vote far)))))
    (dolist (match (seq-take (cl-stable-sort (nreverse near) #'< :key #'car) 4))
      (cl-incf (cddr match)))
    (when far
      (let ((weight (min 0.25 (/ 1.0 (length far)))))
        (dolist (vote far) (cl-incf (cdr vote) weight))))
    (car (seq-reduce (lambda (a b) (if (> (cdr b) (cdr a)) b a))
                     (cdr votes) (car votes)))))

;;; History storage

(cl-defstruct (skk-zenz--history-store (:constructor skk-zenz--make-history-store))
  file table pending)

(defvar skk-zenz--history-stores (make-hash-table :test #'equal))
(defvar skk-zenz--history-timer nil)
(defvar skk-zenz--history-serial 0)

(defun skk-zenz--valid-example-p (example)
  "Return non-nil if EXAMPLE can be used in a contextual vote."
  (pcase example
    (`((,time ,pid ,serial) ,word ,profile)
     (and (numberp time) (integerp pid) (integerp serial) (stringp word)
          (proper-list-p profile)
          (cl-every (lambda (pair)
                      (and (consp pair) (stringp (car pair))
                           (numberp (cdr pair)) (<= 0 (cdr pair) 1)))
                    profile)))
    (_ nil)))

(defun skk-zenz--read-history (file)
  "Read the versioned history table from FILE, or create an empty table."
  (let ((table (make-hash-table :test #'equal)))
    (when (and file (file-exists-p file))
      (with-temp-buffer
        (let ((coding-system-for-read 'utf-8))
          (insert-file-contents file))
        (pcase (let ((read-circle nil)) (read (current-buffer)))
          (`(skk-zenz-contextual 1 ,entries)
           (dolist (entry entries)
             (unless (and (consp entry) (length= (car entry) 3)
                          (cl-every #'stringp (car entry))
                          (cl-every #'skk-zenz--valid-example-p (cdr entry)))
               (error "Invalid history entry in %s" file))
             (puthash (car entry) (cdr entry) table)))
          (_ (error "Unrecognized skk-zenz history in %s" file)))
        (skip-chars-forward " \t\n\r")
        (unless (eobp) (error "Unexpected data after history in %s" file))))
    table))

(defun skk-zenz--history-store (base)
  "Return the history store for legacy file name BASE, or memory for nil."
  (let ((file (and base (concat (expand-file-name base) ".contextual"))))
    (or (gethash file skk-zenz--history-stores)
        (puthash file
                 (skk-zenz--make-history-store
                  :file file :table (skk-zenz--read-history file))
                 skk-zenz--history-stores))))

(defun skk-zenz--apply-example (table key example)
  "Apply EXAMPLE to TABLE under KEY; a nil word retracts its ID."
  (let* ((id (car example))
         (previous (cl-remove id (gethash key table) :key #'car :test #'equal))
         (updated (if (cadr example)
                      ;; An idle writer may flush older examples after a peer.
                      (seq-take (cl-stable-sort (cons example previous) #'>
                                                :key #'caar) 32)
                    previous)))
    (if updated (puthash key updated table) (remhash key table))))

(defun skk-zenz--change-example (store key example)
  "Apply EXAMPLE for KEY in STORE and arrange to save the change."
  (skk-zenz--apply-example (skk-zenz--history-store-table store) key example)
  (when (skk-zenz--history-store-file store)
    (push (cons key example) (skk-zenz--history-store-pending store))
    (unless skk-zenz--history-timer
      (setq skk-zenz--history-timer
            (run-with-idle-timer 3 t #'skk-zenz--flush-history))
      (add-hook 'kill-emacs-hook #'skk-zenz--flush-history-on-exit))))

(defun skk-zenz--write-history (file table)
  "Atomically replace FILE with the versioned contents of TABLE."
  (let ((tmp (make-temp-file (concat file "."))))
    (unwind-protect
        (progn
          (with-temp-buffer
            (let ((print-length nil) (print-level nil) (float-output-format nil)
                  (coding-system-for-write 'utf-8-unix))
              (insert "(skk-zenz-contextual 1 (\n")
              (maphash (lambda (key examples)
                         (prin1 (cons key examples) (current-buffer))
                         (insert "\n"))
                       table)
              (insert "))\n")
              (write-region (point-min) (point-max) tmp nil 'silent)))
          (rename-file tmp file t))
      (when (file-exists-p tmp) (delete-file tmp)))))

(defun skk-zenz--save-history-store (store)
  "Merge pending changes in STORE with other writers under the file lock."
  (let ((file (skk-zenz--history-store-file store))
        (create-lockfiles t))
    (make-directory (file-name-directory file) t)
    (when (file-locked-p file) (error "History file is busy: %s" file))
    ;; Avoid prompting during an idle save when another Emacs has the lock.
    (cl-letf (((symbol-function 'ask-user-about-lock)
               (lambda (&rest _) (error "History file is busy: %s" file))))
      (lock-file file))
    (unless (eq t (file-locked-p file)) (error "Could not lock %s" file))
    (unwind-protect
        (let ((table (skk-zenz--read-history file)))
          (pcase-dolist (`(,key . ,example)
                         (reverse (skk-zenz--history-store-pending store)))
            (skk-zenz--apply-example table key example))
          (skk-zenz--write-history file table)
          (setf (skk-zenz--history-store-table store) table
                (skk-zenz--history-store-pending store) nil))
      (unlock-file file))))

(defun skk-zenz--flush-history ()
  "Save queued history changes, retaining them for retry on error."
  (let (pending)
    (maphash (lambda (_ store)
               (when (skk-zenz--history-store-pending store)
                 (condition-case err
                     (skk-zenz--save-history-store store)
                   (error
                    (setq pending t)
                    (message "skk-zenz: %s" (error-message-string err))))))
             skk-zenz--history-stores)
    (unless pending
      (when skk-zenz--history-timer (cancel-timer skk-zenz--history-timer))
      (setq skk-zenz--history-timer nil)
      (remove-hook 'kill-emacs-hook #'skk-zenz--flush-history-on-exit))
    (not pending)))

(defun skk-zenz--flush-history-on-exit ()
  "Flush history before exit, allowing a concurrent save time to finish."
  (let ((deadline (+ (float-time) 2)))
    (while (and (not (skk-zenz--flush-history)) (< (float-time) deadline))
      (sleep-for 0.1))))

(provide 'skk-zenz-contextual)
;;; skk-zenz-contextual.el ends here
