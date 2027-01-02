;; expect: #t
;; exact and inexact->exact of a complex number (ledger R144) and of what is not a number (ledger R147), at run
;; time.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m74-2027-01-02.md, the ruling):
;;   An inexact complex is converted part by part, each part as a real is, and the parts are put together again:
;;     (exact 2.5+0.5i) is 5/2+1/2i.  An imaginary part that converts to exact 0 leaves a real: (exact 2.0+0.0i)
;;     is 2.
;;   A part that is an infinity or a NaN is refused as a real one is, &assertion with that part as the irritant.
;;     The imaginary part is converted first, so it is the irritant when both parts are refused.
;;   An exact number, real or complex, is returned as it is.
;;   Anything that is not a number is refused: &assertion, message "not a number", the argument as the irritant.
;;   exact is inexact->exact under another name, and both refusals name inexact->exact.
;;
;; WHERE THE EXPECTED ANSWERS COME FROM.  Every answer is Chez 10.1.0's (cells-r1/ in the M74 archive).  A row
;; named OURS expects this tree's refusal where Chez's differs: Chez names exact in the refusal of a part that has
;; no exact value, whichever of the two procedures was called, and names the procedure called in the refusal of a
;; non-number.  The irritants are Chez's in every row.  With its own procedures Chez fails the OURS rows and no
;; other.
;;
;; An expected answer is built from exact integers and never with the procedures under test.  A refusal is read as
;; its kind, its who, its message where the row asks for it, and its irritants.  An answer or an irritant is
;; compared as (number <text>), with the text written by the host so that a NaN compares, or as (other <value>),
;; so that nothing that is not a number can pass for one.
;;
;; The CONTROL rows are answers that master d578b63 already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (d578b63) every row but the CONTROL rows fails: an inexact complex and a
;; non-number come back unchanged.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (kind e)
  (cond ((implementation-restriction-violation? e) 'restriction)
        ((lexical-violation? e) 'lexical)
        ((assertion-violation? e) 'assertion)
        (else 'other)))
(define (t x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))
;; A value as a row compares it: a number as (number <what t writes>), anything else as (other <itself>).  The two
;; tags keep a number apart from a string or a list that spells it.
(define (shown x) (if (number? x) (list 'number (t x)) (list 'other x)))
(define (shown-list l) (if (null? l) '() (cons (shown (car l)) (shown-list (cdr l)))))
;; what (thunk) answers, or the kind, who and irritants of what it raises
(define (r thunk)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e) (shown-list (condition-irritants e))))))
    (shown (thunk))))
;; the same with the message
(define (rm thunk)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (message-condition? e) (condition-message e))
                      (and (irritants-condition? e) (shown-list (condition-irritants e))))))
    (shown (thunk))))
;; what r reads of an assertion with this who and these irritants, and what rm reads of one with this message
(define (refused who . irritants) (list 'raised 'assertion who (shown-list irritants)))
(define (refused-m who message . irritants) (list 'raised 'assertion who message (shown-list irritants)))
(define (rect x y) (make-rectangular x y))
(define (pow2 n)
  (if (< n 0)
      (/ 1 (bitwise-arithmetic-shift 1 (- 0 n)))
      (bitwise-arithmetic-shift 1 n)))
(define fl-min (inexact (pow2 -1074)))

;; ---- A. an inexact complex is converted part by part ----
(want "A exact 2.0+1.0i" (r (lambda () (exact (rect 2.0 1.0)))) (shown (rect 2 1)))
(want "A inexact->exact 2.0+1.0i" (r (lambda () (inexact->exact (rect 2.0 1.0)))) (shown (rect 2 1)))
(want "A exact 2.5+0.5i" (r (lambda () (exact (rect 2.5 0.5)))) (shown (rect 5/2 1/2)))
(want "A inexact->exact 2.5+0.5i" (r (lambda () (inexact->exact (rect 2.5 0.5)))) (shown (rect 5/2 1/2)))
(want "A exact -2.5-0.5i" (r (lambda () (exact (rect -2.5 -0.5)))) (shown (rect -5/2 -1/2)))
(want "A exact 0.1-0.2i"
      (r (lambda () (exact (rect 0.1 -0.2))))
      (shown (rect 3602879701896397/36028797018963968 -3602879701896397/18014398509481984)))
(want "A inexact->exact 0.1-0.2i"
      (r (lambda () (inexact->exact (rect 0.1 -0.2))))
      (shown (rect 3602879701896397/36028797018963968 -3602879701896397/18014398509481984)))
(want "A parts far apart: exact 1e300+1e-300i"
      (r (lambda () (exact (rect 1e300 1e-300))))
      (shown (rect (* 1681218273811815 (pow2 946)) (/ 6032057205060441 (pow2 1049)))))
(want "A the smallest double as a part" (r (lambda () (exact (rect fl-min 1.0)))) (shown (rect (pow2 -1074) 1)))
(want "A integral parts past the fixnums: exact 1e18-4e9i"
      (r (lambda () (exact (rect 1e18 -4e9)))) (shown (rect 1000000000000000000 -4000000000)))
(want "A parts at the edge of the fixnums: exact 536870912.0-536870912.0i"
      (r (lambda () (exact (rect 536870912.0 -536870912.0)))) (shown (rect 536870912 -536870912)))
;; an exact part beside an inexact one makes an inexact complex
(want "A (make-rectangular 2 1.5)" (r (lambda () (exact (make-rectangular 2 1.5)))) (shown (rect 2 3/2)))
(want "A (make-rectangular 2.5 1)" (r (lambda () (exact (make-rectangular 2.5 1)))) (shown (rect 5/2 1)))

;; ---- B. an imaginary part that converts to 0 leaves a real ----
(want "B exact 2.0+0.0i" (r (lambda () (exact (rect 2.0 0.0)))) (shown 2))
(want "B exact 2.0-0.0i" (r (lambda () (exact (rect 2.0 -0.0)))) (shown 2))
(want "B inexact->exact 2.5+0.0i" (r (lambda () (inexact->exact (rect 2.5 0.0)))) (shown 5/2))
(want "B exact 0.0+0.0i" (r (lambda () (exact (rect 0.0 0.0)))) (shown 0))
(want "B exact -0.0-0.0i" (r (lambda () (exact (rect -0.0 -0.0)))) (shown 0))
(want "B a zero real part stays: exact -0.0+1.0i" (r (lambda () (exact (rect -0.0 1.0)))) (shown (rect 0 1)))

;; ---- C. a part with no exact value ----
;; Chez: who exact, in every row of this group
(want "OURS C exact +inf.0+1.0i"
      (r (lambda () (exact (rect +inf.0 1.0)))) (refused 'inexact->exact +inf.0))
(want "OURS C inexact->exact +inf.0+1.0i"
      (r (lambda () (inexact->exact (rect +inf.0 1.0))))
      (refused 'inexact->exact +inf.0))
(want "OURS C exact 1.0-inf.0i"
      (r (lambda () (exact (rect 1.0 -inf.0)))) (refused 'inexact->exact -inf.0))
(want "OURS C exact +nan.0+1.0i"
      (r (lambda () (exact (rect +nan.0 1.0)))) (refused 'inexact->exact +nan.0))
(want "OURS C exact 1.0+nan.0i"
      (r (lambda () (exact (rect 1.0 +nan.0)))) (refused 'inexact->exact +nan.0))
(want "OURS C the imaginary part first: exact +inf.0+nan.0i"
      (r (lambda () (exact (rect +inf.0 +nan.0)))) (refused 'inexact->exact +nan.0))
(want "OURS C the imaginary part first: exact +nan.0-inf.0i"
      (r (lambda () (exact (rect +nan.0 -inf.0)))) (refused 'inexact->exact -inf.0))
(want "OURS C the imaginary part first: inexact->exact -inf.0+inf.0i"
      (r (lambda () (inexact->exact (rect -inf.0 +inf.0))))
      (refused 'inexact->exact +inf.0))
;; the message is the real refusal's.  Chez: "no exact representation for ~s"
(want "OURS C the message: exact 1.0+inf.0i"
      (rm (lambda () (exact (rect 1.0 +inf.0))))
      (refused-m 'inexact->exact "no exact equivalent" +inf.0))

;; the message for a NaN is the same one.  Chez: who exact, "no exact representation for ~s"
(want "OURS CONTROL the message for a NaN: inexact->exact +nan.0"
      (rm (lambda () (inexact->exact +nan.0)))
      (refused-m 'inexact->exact "no exact equivalent" +nan.0))
(want "OURS C the message for a NaN part: exact 1.0+nan.0i"
      (rm (lambda () (exact (rect 1.0 +nan.0))))
      (refused-m 'inexact->exact "no exact equivalent" +nan.0))
;; a zero imaginary part does not excuse the real one.  Chez: who exact
(want "OURS C a bad real part beside a zero: exact +inf.0-0.0i"
      (r (lambda () (exact (rect +inf.0 -0.0)))) (refused 'inexact->exact +inf.0))
(want "OURS C a bad real part beside a zero: inexact->exact +nan.0+0.0i"
      (r (lambda () (inexact->exact (rect +nan.0 0.0))))
      (refused 'inexact->exact +nan.0))

;; ---- D. what is not a number ----
;; Chez: who exact
(want "OURS D exact 'a" (r (lambda () (exact 'a))) (refused 'inexact->exact 'a))
(want "D inexact->exact 'a" (r (lambda () (inexact->exact 'a))) (refused 'inexact->exact 'a))
;; Chez: who exact
(want "OURS D exact of a string" (r (lambda () (exact "x"))) (refused 'inexact->exact "x"))
(want "D inexact->exact of a string" (r (lambda () (inexact->exact "x"))) (refused 'inexact->exact "x"))
;; Chez: who exact
(want "OURS D exact #t" (r (lambda () (exact #t))) (refused 'inexact->exact #t))
(want "D inexact->exact of the empty list"
      (r (lambda () (inexact->exact '()))) (refused 'inexact->exact '()))
(want "D inexact->exact of a list"
      (r (lambda () (inexact->exact (list 1.5)))) (refused 'inexact->exact (list 1.5)))
;; Chez: who exact
(want "OURS D exact of a character" (r (lambda () (exact #\a))) (refused 'inexact->exact #\a))
(want "D inexact->exact of a vector"
      (r (lambda () (inexact->exact (vector 1)))) (refused 'inexact->exact (vector 1)))
(want "D inexact->exact #f" (r (lambda () (inexact->exact #f))) (refused 'inexact->exact #f))
;; the message is the one inexact gives.  Chez: "~s is not a number"
(want "OURS D the message: inexact->exact 'a"
      (rm (lambda () (inexact->exact 'a))) (refused-m 'inexact->exact "not a number" 'a))

;; ---- CONTROL ----
(want "CONTROL a flonum: exact 2.5" (r (lambda () (exact 2.5))) (shown 5/2))
(want "CONTROL a flonum: inexact->exact -0.375" (r (lambda () (inexact->exact -0.375))) (shown -3/8))
(want "CONTROL a negative zero: exact -0.0" (r (lambda () (exact -0.0))) (shown 0))
(want "CONTROL an integral flonum: exact 7.0" (r (lambda () (exact 7.0))) (shown 7))
(want "CONTROL a large flonum: exact 1e300" (r (lambda () (exact 1e300))) (shown (* 1681218273811815 (pow2 946))))
;; 2^29 is the first integer past the fixnums: an integral flonum from there on takes the general conversion
(want "CONTROL the first integral flonum past the fixnums: exact 536870912.0"
      (r (lambda () (exact 536870912.0))) (shown 536870912))
(want "CONTROL the last negative fixnum as a flonum: exact -536870912.0"
      (r (lambda () (exact -536870912.0))) (shown -536870912))
(want "CONTROL an exact integer" (r (lambda () (exact 7))) (shown 7))
(want "CONTROL an exact ratio" (r (lambda () (inexact->exact 1/3))) (shown 1/3))
(want "CONTROL a bignum" (r (lambda () (exact (pow2 200)))) (shown (pow2 200)))
(want "CONTROL an exact complex: exact 2+i" (r (lambda () (exact (rect 2 1)))) (shown (rect 2 1)))
(want "CONTROL an exact complex: inexact->exact 1/3-2/5i"
      (r (lambda () (inexact->exact (rect 1/3 -2/5)))) (shown (rect 1/3 -2/5)))
(want "CONTROL an exact complex with a tiny imaginary part"
      (r (lambda () (exact (rect 1 (pow2 -2000))))) (shown (rect 1 (pow2 -2000))))
(want "CONTROL an exact complex past the double range"
      (r (lambda () (exact (rect (pow2 2000) 1)))) (shown (rect (pow2 2000) 1)))
;; Chez: who exact
(want "OURS CONTROL an infinity: exact +inf.0"
      (rm (lambda () (exact +inf.0)))
      (refused-m 'inexact->exact "no exact equivalent" +inf.0))
;; Chez: who exact
(want "OURS CONTROL a NaN: inexact->exact +nan.0"
      (r (lambda () (inexact->exact +nan.0))) (refused 'inexact->exact +nan.0))
(want "CONTROL the other direction: inexact 2+i" (r (lambda () (inexact (rect 2 1)))) (shown (rect 2.0 1.0)))
(want "CONTROL the other direction: exact->inexact 5/2+1/2i"
      (r (lambda () (exact->inexact (rect 5/2 1/2)))) (shown (rect 2.5 0.5)))
(want "CONTROL the other direction refuses a non-number" (r (lambda () (inexact 'a))) (refused 'inexact 'a))

(display (if (null? fails) #t (reverse fails)))
