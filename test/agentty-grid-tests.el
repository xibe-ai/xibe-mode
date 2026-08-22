;; -*- lexical-binding: t; -*-
;; ORACLE: random frame sequences through the REAL decoder+replay vs a
;; trivial reference model. Any divergence = the corruption, minimized.
;;
;; Run from the project root:  make test   (or)  emacs -Q --batch -l test/agentty-grid-tests.el
(let ((root (expand-file-name
             ".." (file-name-directory (or load-file-name buffer-file-name)))))
  (load (expand-file-name "agentty-grid.el" root) nil t))
(agentty-grid-available-p)
(defun enc-u16 (n) (unibyte-string (logand n 255) (ash n -8)))
(defun enc-u32 (n) (unibyte-string (logand n 255) (logand (ash n -8) 255)
                                   (logand (ash n -16) 255) (logand (ash n -24) 255)))
(defun gframe (type cols rows base payload)
  ;; v2 wire: ESC _ G <u32 payload_len LE> <payload> ESC \
  (let ((body (concat (unibyte-string 2 type 0 0)
                      (enc-u16 cols) (enc-u16 rows) (enc-u16 base) payload)))
    (concat "\e_G" (enc-u32 (length body)) body "\e\\")))
(defun gruns (rs)
  (apply #'concat (enc-u16 (length rs))
         (mapcar (lambda (r)
                   (concat (enc-u16 (nth 0 r)) (enc-u16 (nth 1 r))
                           (enc-u16 (length (nth 2 r))) (enc-u16 0) (nth 2 r)))
                 rs)))
;; reference model -------------------------------------------------------------
(defvar m-hist nil)  ; list of committed row strings (in order)
(defvar m-live nil)  ; vector-of-strings live region (list)
(defun m-ensure-rows (n) (while (< (length m-live) n) (setq m-live (append m-live (list "")))))
(defun m-patch (row col text)
  (m-ensure-rows (1+ row))
  (let* ((line (nth row m-live))
         (line (if (< (length line) col)
                   (concat line (make-string (- col (length line)) ?\s))
                 line))
         (new (concat (substring line 0 col) text
                      (if (> (length line) (+ col (length text)))
                          (substring line (+ col (length text))) ""))))
    (setf (nth row m-live) new)))
(defun m-resize (rows)
  (if (> (length m-live) rows)
      (setq m-live (cl-subseq m-live 0 rows))
    (m-ensure-rows rows)))
(defun m-clear () (setq m-live nil))
(defun m-commit (n)
  (m-ensure-rows n)
  (setq m-hist (append m-hist (cl-subseq m-live 0 n))
        m-live (nthcdr n m-live)))
(defun m-expected ()
  ;; HISTORY IS IMMUTABLE (blank rows included), each line newline-terminated.
  ;; Only trailing blank LIVE rows trim; no final newline after live content.
  (let ((live m-live))
    (while (and live (string-match-p "\\`[ \t]*\\'" (car (last live))))
      (setq live (butlast live)))
    (concat (mapconcat (lambda (r) (concat r "\n")) m-hist "")
            (string-join live "\n"))))
;; driver ----------------------------------------------------------------------
(defun run-oracle (seed steps)
  (random (format "seed%d" seed))
  (setq m-hist nil m-live nil)
  (with-temp-buffer
    (setq-local agentty-grid--term (agentty-grid--new))
    (unwind-protect
        (cl-block oracle
      (dotimes (step steps)
        (let* ((choice (random 10)) frame)
          (cond
           ((< choice 5)  ; DIFF: 1-4 runs at random rows/cols
            (let ((rs nil))
              (dotimes (_ (1+ (random 4)))
                (let ((row (random 12)) (col (random 8))
                      (text (format "%c%c%c" (+ ?a (random 26)) (+ ?a (random 26)) (+ ?a (random 26)))))
                  (push (list row col text) rs)
                  (m-patch row col text)))
              (setq frame (gframe 0 80 12 0 (gruns (nreverse rs))))))
           ((< choice 7)  ; RESIZE
            (let ((rows (1+ (random 14))))
              (m-resize rows)
              (setq frame (gframe 2 80 rows 0 (enc-u16 0)))))
           ((< choice 8)  ; CLEAR
            (m-clear)
            (setq frame (gframe 4 80 0 0 (enc-u16 0))))
           (t             ; COMMIT 1-3
            (let ((n (1+ (random 3))))
              (m-commit n)
              (setq frame (gframe 6 0 n 0 (enc-u16 0))))))
          (agentty-grid--apply-chunks (list (agentty-grid--feed agentty-grid--term frame)))
          (let ((got (buffer-substring-no-properties (point-min) (point-max)))
                (want (m-expected)))
            (unless (equal got want)
              (princ (format "MISMATCH seed=%d step=%d\nWANT=<%s>\nGOT =<%s>\n"
                             seed step
                             (replace-regexp-in-string "\n" "|" want)
                             (replace-regexp-in-string "\n" "|" got)))
              (cl-return-from oracle nil)))))
          t)
      ;; Return the handle to the pool: `agentty-grid--new' allocates from a
      ;; fixed MAX_TERMS=16 slot table, so leaking one per seed exhausts it
      ;; after 16 seeds and `--new' starts returning nil.
      (when agentty-grid--term
        (agentty-grid--free agentty-grid--term)))))
(let ((fails 0))
  (dotimes (seed 30)
    (unless (run-oracle seed 60) (cl-incf fails)))
  (princ (format "oracle: %d/30 seeds failed\n" fails)))

;; ── WIDE-CHARACTER ORACLE ────────────────────────────────────────────────────
;; The model above is char-indexed and cannot express double-width glyphs.
;; This second oracle models each live row as a CELL GRID (one slot per display
;; column; a wide glyph fills its lead slot with the char and the next slot
;; with the `:cont' sentinel) so it reproduces true terminal semantics:
;; writing to ANY cell a wide glyph covers destroys the whole glyph, blanking
;; the orphaned half.  We render the model to the same string the buffer holds
;; and demand byte-for-byte agreement with the real decoder+replay.
(defvar mw-live nil)                    ; list of cell-vectors (live rows)
(defvar mw-hist nil)                    ; list of rendered history strings
(defun mw-cellrow (n) (while (< (length mw-live) n) (setq mw-live (append mw-live (list (vector))))))
(defun mw-render-row (cells)
  (let ((s "") (i 0) (n (length cells)))
    (while (< i n)
      (let ((c (aref cells i)))
        (cond ((eq c :cont) (setq i (1+ i)))         ; orphaned trailing half already handled
              ((null c) (setq s (concat s " ")) (setq i (1+ i)))
              (t (setq s (concat s (char-to-string c)))
                 (setq i (+ i (char-width c))))))) ; skip the cont slot of a wide glyph
    s))
(defun mw-set (cells col ch)
  "Return CELLS with display-column COL set to CH (a char), width-aware."
  (let* ((w (char-width ch))
         (need (+ col w))
         (v (if (>= (length cells) need) (copy-sequence cells)
              (vconcat cells (make-vector (- need (length cells)) nil)))))
    ;; if COL lands on the CONT half of a wide glyph, blank its lead
    (when (and (> col 0) (eq (aref v col) :cont)) (aset v (1- col) nil))
    ;; if the cell after our span is a CONT, its lead is inside us -> blank both
    (when (and (< need (length v)) (eq (aref v need) :cont)) (aset v need nil))
    (aset v col ch)
    (when (= w 2) (aset v (1+ col) :cont))
    v))
(defun mw-patch (row col text)
  (mw-cellrow (1+ row))
  (let ((cells (nth row mw-live)) (c col))
    (dolist (ch (string-to-list text))
      (setq cells (mw-set cells c ch))
      (setq c (+ c (char-width ch))))
    (setf (nth row mw-live) cells)))
(defun mw-expected ()
  (let ((live (mapcar #'mw-render-row mw-live)))
    (while (and live (string-match-p "\\`[ \t]*\\'" (car (last live))))
      (setq live (butlast live)))
    (concat (mapconcat (lambda (r) (concat r "\n")) mw-hist "")
            (string-join live "\n"))))
(defvar wide-alphabet '("a" "b" "世" "界" "─" "┐" "い" "z"))
(defun run-oracle-wide (seed steps)
  (random (format "wseed%d" seed))
  (setq mw-hist nil mw-live nil)
  (with-temp-buffer
    (setq-local agentty-grid--surface 0)
    (setq-local agentty-grid--home (copy-marker (point-min)))
    (setq-local tab-width 1) (setq-local indent-tabs-mode nil)
    (setq-local agentty-grid--term (agentty-grid--new))
    (unwind-protect
        (cl-block ow
          (dotimes (step steps)
            (let* ((choice (random 10)) frame)
              (cond
               ((< choice 6)            ; DIFF with wide glyphs
                (let ((rs nil))
                  (dotimes (_ (1+ (random 3)))
                    (let* ((row (random 6)) (col (random 10))
                           (text (mapconcat #'identity
                                            (cl-loop repeat (1+ (random 3))
                                                     collect (nth (random (length wide-alphabet))
                                                                  wide-alphabet)) "")))
                      (push (list row col text) rs)
                      (mw-patch row col text)))
                  (setq frame
                        (gframe 0 40 6 0
                                (apply #'concat (enc-u16 (length rs))
                                       (mapcar (lambda (r)
                                                 (let ((bytes (encode-coding-string (nth 2 r) 'utf-8)))
                                                   (concat (enc-u16 (nth 0 r)) (enc-u16 (nth 1 r))
                                                           (enc-u16 (length (nth 2 r))) (enc-u16 0) bytes)))
                                               (nreverse rs)))))))
               (t                       ; CLEAR
                (setq mw-live nil)
                (setq frame (gframe 4 40 0 0 (enc-u16 0)))))
              (agentty-grid--apply-chunks (list (agentty-grid--feed agentty-grid--term frame)))
              (let ((got (buffer-substring-no-properties (point-min) (point-max)))
                    (want (mw-expected)))
                (unless (equal got want)
                  (princ (format "WIDE MISMATCH seed=%d step=%d\nWANT=<%s>\nGOT =<%s>\n"
                                 seed step
                                 (replace-regexp-in-string "\n" "|" want)
                                 (replace-regexp-in-string "\n" "|" got)))
                  (cl-return-from ow nil)))))
          t)
      (when agentty-grid--term (agentty-grid--free agentty-grid--term)))))
(let ((fails 0))
  (dotimes (seed 30)
    (unless (run-oracle-wide seed 40) (cl-incf fails)))
  (princ (format "wide-oracle: %d/30 seeds failed\n" fails)))

;; ── FRAMING REGRESSION ───────────────────────────────────────────────────────
;; maya's APC body is raw binary and NOT escaped, so it can itself contain the
;; bytes 0x1b 0x5c (a fake ESC\ terminator).  The decoder must frame by
;; STRUCTURE, not by scanning for ESC\, or those bytes truncate the frame and
;; shred everything after it.  Prove a frame carrying 1b 5c in a header field,
;; followed by a real frame in the SAME feed, still renders the second frame.
(defun framing-regression ()
  (with-temp-buffer
    (setq-local agentty-grid--surface 0)
    (setq-local agentty-grid--home (copy-marker (point-min)))
    (setq-local tab-width 1) (setq-local indent-tabs-mode nil)
    (setq-local agentty-grid--term (agentty-grid--new))
    (unwind-protect
        (let* ((u16 (lambda (n) (unibyte-string (logand n 255) (ash n -8))))
               (u32 (lambda (n) (unibyte-string (logand n 255) (logand (ash n -8) 255)
                                                (logand (ash n -16) 255) (logand (ash n -24) 255))))
               (wrap (lambda (payload)   ; v2 envelope: ESC_G <u32 len> payload ESC\
                       (concat "\e_G" (funcall u32 (length payload)) payload "\e\\")))
               (mkrun (lambda (row col text)
                        (concat (funcall u16 row) (funcall u16 col)
                                (funcall u16 (length text)) (funcall u16 0)
                                (encode-coding-string text 'utf-8))))
               ;; base_row = 0x5c1b  →  little-endian bytes 1b 5c inside the payload
               (bad  (funcall wrap (concat (unibyte-string 2 0 0 0)
                             (funcall u16 40) (funcall u16 1) (funcall u16 #x5c1b)
                             (funcall u16 0))))
               (good (funcall wrap (concat (unibyte-string 2 0 0 0)
                             (funcall u16 40) (funcall u16 1) (funcall u16 0)
                             (funcall u16 1) (funcall mkrun 0 0 "AFTER")))))
          ;; feed both in one chunk AND byte-split, both must yield "AFTER"
          (agentty-grid--apply-chunks (list (agentty-grid--feed agentty-grid--term (concat bad good))))
          (let ((one (buffer-substring-no-properties
                      (agentty-grid--home-pos) (line-end-position))))
            (goto-char (point-max))
            (let ((all (concat bad good)) (ok t))
              (dotimes (k (length all))
                (agentty-grid--apply-chunks
                 (list (agentty-grid--feed agentty-grid--term (substring all k (1+ k))))))
              (goto-char (agentty-grid--home-pos))
              (let ((split (buffer-substring-no-properties (point) (line-end-position))))
                (setq ok (and (string= one "AFTER") (string= split "AFTER")))
                (unless ok
                  (princ (format "FRAMING MISMATCH one=%S split=%S\n" one split)))
                ok))))
      (when agentty-grid--term (agentty-grid--free agentty-grid--term)))))
(princ (format "framing-regression: %s\n"
               (if (framing-regression) "ok" "FAILED")))

;; ── UTF-8 CHUNK-SPLIT REGRESSION ─────────────────────────────────────────
;; A multibyte run split mid-codepoint across pty chunks must NOT reach
;; `make_string' half-assembled — that signals `wrong-type-argument
;; utf-8-string-p' and kills the filter (the box-drawing + ^@^@ error).  Feed a
;; CJK+emoji line one BYTE at a time and demand it reassembles intact.
(defun utf8-split-regression ()
  (with-temp-buffer
    (setq-local agentty-grid--surface 0)
    (setq-local agentty-grid--home (copy-marker (point-min)))
    (setq-local tab-width 1) (setq-local indent-tabs-mode nil)
    (setq-local agentty-grid--term (agentty-grid--new))
    (unwind-protect
        (let* ((u16 (lambda (n) (unibyte-string (logand n 255) (ash n -8))))
               (u32 (lambda (n) (unibyte-string (logand n 255) (logand (ash n -8) 255)
                                                (logand (ash n -16) 255) (logand (ash n -24) 255))))
               (want "日本語A\U0001F389B")
               (bytes (encode-coding-string want 'utf-8))
               (payload (concat (unibyte-string 2 0 0 0)
                              (funcall u16 40) (funcall u16 1) (funcall u16 0)
                              (funcall u16 1)
                              (funcall u16 0) (funcall u16 0)
                              (funcall u16 (length want)) (funcall u16 0) bytes))
               (frame (concat "\e_G" (funcall u32 (length payload)) payload "\e\\"))
               (ok t))
          (condition-case _
              (dotimes (k (length frame))
                (agentty-grid--apply-chunks
                 (list (agentty-grid--feed agentty-grid--term (substring frame k (1+ k))))))
            (error (setq ok nil)))
          (goto-char (agentty-grid--home-pos))
          (let ((got (buffer-substring-no-properties (point) (line-end-position))))
            (unless (string= got want)
              (setq ok nil) (princ (format "UTF8-SPLIT got %S want %S\n" got want)))
            ok))
      (when agentty-grid--term (agentty-grid--free agentty-grid--term)))))
(princ (format "utf8-split-regression: %s\n"
               (if (utf8-split-regression) "ok" "FAILED")))
