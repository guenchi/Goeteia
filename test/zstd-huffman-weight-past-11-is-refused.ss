;; expect: #t
;; A Huffman weight past 11 is refused where it is read (M56 step 2,
;; amendment 2).  A literals table gives its weights directly, four bits
;; each, or FSE-coded, where a weight is any symbol of the weights' own
;; FSE table, up to 255.  $huf-from-weights adds 2^(w-1) for each weight
;; w, and the sum's highest bit gives the longest code, which may be 11
;; bits.  Until step 2 only that length was checked (mx > 11).  Step 2
;; masks the sum with #x1FFFFFFF in $hb to keep it on the machine path,
;; and a weight of 30 or more makes the sum 2^29 or more, which the mask
;; cuts: 2^200 becomes 0, and mx would pass.  So the weight itself is now
;; refused, before the shift.
;;
;; Each frame is hand-written: the magic; descriptor 32 (one segment,
;; the content size in one byte, 4); one last compressed block; a
;; literals header of type 2 (one stream, 4 bytes regenerated); the
;; table's description; and a sequences byte 0.
;; - Direct form: 129 (two weights given, the last one implied), one byte
;;   of two 4-bit weights, then a stream byte.  With 11 and 0 the implied
;;   weight is 11 too: a 1-bit code for symbols 0 and 2, and the stream
;;   byte 176 reads 0 2 2 0.
;; - FSE form: the description's size, then the weights' FSE table, which
;;   has accuracy log 5, symbol 0 at probability 0, repeat flags for the
;;   zeros up to the weight W, and W at probability 32, so every state
;;   reads W.  Then a 1-byte stream holding only its end mark: the first
;;   two reads run past its start, and the decoder takes the weights
;;   W and W and stops.  For W = 200 the flags are 66 threes and a 1.
;;
;; The rows:
;;   1  direct 11 (and the implied 11): decodes to (0 2 2 0), the control
;;      that 11 passes the weight check;
;;   2  direct 11 and 11: the code would be 12 bits long, refused by the
;;      length check, not by the weight check;
;;   3  direct 12 and 4  direct 15: refused by the weight check;
;;   5  FSE 11 and 11: refused by the length check;
;;   6  FSE 12 and 12 and 7  FSE 200 and 200: refused by the weight
;;      check.  Row 7 is the one that needs the check: without it, and
;;      with the mask, its sum of 2^200 would read as 0.
;; ON THE TREE BEFORE THE CHANGE rows 3, 4, 6 and 7 are refused by the
;; length check, "huffman code longer than 11 bits", and read red.
(import (rnrs) (gfx zstd))

(define fails '())
(define (want row got expect)
  (unless (equal? got expect)
    (set! fails (cons (list row 'got got 'want expect) fails))))

(let ((need (- 300000 (* 65536 (%mem-size)))))
  (when (> need 0) (%mem-grow (quotient (+ need 65535) 65536))))
(define SRC 100000)
(define DST 150000)
(define SCRATCH 200000)
(define (load! base bs)
  (let put ((b bs) (i 0))
    (when (pair? b) (%mem-u8-set! (+ base i) (car b)) (put (cdr b) (+ i 1)))))
(define (llen l) (let loop ((l l) (n 0)) (if (null? l) n (loop (cdr l) (+ n 1)))))
;; the bytes a frame decodes to, or the message it is refused with
(define (outcome frame)
  (load! SRC frame)
  (guard (e ((message-condition? e) (condition-message e)) (#t 'other))
    (let ((n (zstd-decode! SRC (llen frame) DST SCRATCH)))
      (let collect ((i (- n 1)) (acc '()))
        (if (< i 0) acc (collect (- i 1) (cons (%mem-u8-ref (+ DST i)) acc)))))))

;; block header 61: last, compressed, 7 bytes; literals header 66 192 0:
;; 4 regenerated, 3 compressed
(define (direct w0 w1)
  (append '(40 181 47 253 32 4 61 0 0 66 192 0 129)
          (list (+ (* 16 w0) w1))
          '(176 0)))
;; block header 77: 9 bytes; literals header 66 64 1: 4 regenerated, 5
;; compressed; description size 4 (3 table bytes, 1 stream byte)
(define (fse table)
  (append '(40 181 47 253 32 4 77 0 0 66 64 1 4) table '(1 0)))
(define fse-11 (fse '(16 254 126)))
(define fse-12 (fse '(16 126 127)))
;; block header 205: 25 bytes; literals header 66 64 5: 21 compressed;
;; description size 20 (19 table bytes, 1 stream byte)
(define fse-200
  (append '(40 181 47 253 32 4 205 0 0 66 64 5 20 16 254)
          '(255 255 255 255 255 255 255 255 255 255 255 255 255 255 255)
          '(191 31 1 0)))

(define length-check "huffman code longer than 11 bits")
(define weight-check "huffman weight larger than 11")
(want 'direct-11-decodes (outcome (direct 11 0)) '(0 2 2 0))
(want 'direct-11-11-too-long (outcome (direct 11 11)) length-check)
(want 'direct-12 (outcome (direct 12 0)) weight-check)
(want 'direct-15 (outcome (direct 15 0)) weight-check)
(want 'fse-11-11-too-long (outcome fse-11) length-check)
(want 'fse-12 (outcome fse-12) weight-check)
(want 'fse-200 (outcome fse-200) weight-check)

(display (if (null? fails) #t (reverse fails)))
