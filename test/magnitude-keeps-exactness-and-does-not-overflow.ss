;; expect: #t
;; magnitude (ledger R129), at run time.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m69-2026-12-18.md, the ruling):
;;   A real answers its absolute value with its exactness; a flonum through flabs, so -0.0 gives 0.0.
;;   An exact non-real answers the exact root when the sum of squares is the square of a rational, and otherwise an
;;     inexact root computed with exact power-of-two scaling, so 2^600+2^600i does not overflow and 2^-600+2^-600i does
;;     not underflow on the way.
;;   An inexact complex: an infinite part gives +inf.0 even beside a NaN, else a NaN part gives +nan.0; else both parts
;;     are scaled by 2^-600 when the larger is above 2^500, or by 2^600 when it is below 2^-500, then
;;     (flsqrt (+ (* x x) (* y y))), then scaled back.
;;   Anything else raises &assertion, who magnitude, with the argument as the first irritant.
;;
;; Every expected answer is Chez 10.1.0's.  For the inexact pairs it is also the ruled method computed with Chez's IEEE
;; operations (cells-r1/probes/scaled-naive.chez.out in the M69 archive), which equals Chez's own magnitude on every
;; pair here.  Chez's magnitude is the C library's hypot, and on other pairs the ruled method can differ from it by
;; one ulp in either direction (PRE-READ.md, section d), so no such pair is pinned here.  The subnormal is written as
;; goeteia writes it, with no width.
;;
;; The CONTROL rows are answers that master cbb0998 already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (cbb0998) every row but the CONTROL rows fails: an exact argument gets a flonum, the
;; far pairs overflow or underflow, an infinity beside a NaN gives +nan.0, and the condition's who is *.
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
(define (m x)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (car (condition-irritants e))))))
    (t (magnitude x))))
;; an exact power of two, 2^n, for n >= 0
(define (pow2 n)
  (let loop ((i 0) (r 1))
    (if (= i n) r (loop (+ i 1) (* r 2)))))

(want "CONTROL magnitude is a procedure" (procedure? magnitude) #t)
(want "a real keeps its exactness: 5" (m 5) "5 exact")
(want "a real keeps its exactness: -5" (m -5) "5 exact")
(want "a real keeps its exactness: 0" (m 0) "0 exact")
(want "a real keeps its exactness: -1/2" (m -1/2) "1/2 exact")
(want "a real keeps its exactness: -7/3" (m -7/3) "7/3 exact")
(want "a real keeps its exactness: -2^60" (m (- (pow2 60))) (t (pow2 60)))
(want "a real keeps its exactness, past the double range: -2^1100" (m (- (pow2 1100))) (t (pow2 1100)))
(want "a real keeps its exactness, past the double range: -2^1100/3" (m (- (/ (pow2 1100) 3))) (t (/ (pow2 1100) 3)))
(want "CONTROL an inexact real: -2.5" (m -2.5) "2.5 inexact")
(want "CONTROL an inexact real: -0.0 gives 0.0" (m -0.0) "0.0 inexact")
(want "CONTROL an inexact real: -inf.0" (m -inf.0) "+inf.0 inexact")
(want "CONTROL an inexact real: +nan.0" (m +nan.0) "+nan.0 inexact")
(want "an exact root: 3+4i" (m 3+4i) "5 exact")
(want "an exact root: 3/5+4/5i" (m 3/5+4/5i) "1 exact")
(want "an exact root: 5+12i" (m 5+12i) "13 exact")
(want "an exact root: -5-12i" (m -5-12i) "13 exact")
(want "an exact root: +3i" (m +3i) "3 exact")
(want "an exact root: -3/4i" (m -3/4i) "3/4 exact")
(want "an exact root, past the double range: 3*2^600+4*2^600i"
      (m (make-rectangular (* 3 (pow2 600)) (* 4 (pow2 600))))
      (t (* 5 (pow2 600))))
(want "CONTROL no exact root: 1+i" (m 1+i) "1.4142135623730951 inexact")
(want "no exact root, and no overflow on the way: 2^600+2^600i"
      (m (make-rectangular (pow2 600) (pow2 600)))
      "5.8683011947898095e180 inexact")
(want "no exact root, and no underflow on the way: 2^-600+2^-600i"
      (m (make-rectangular (/ 1 (pow2 600)) (/ 1 (pow2 600))))
      "3.4081413574608386e-181 inexact")
(want "CONTROL no exact root, past the double range: 2^1100+2^1100i"
      (m (make-rectangular (pow2 1100) (pow2 1100)))
      "+inf.0 inexact")
(want "CONTROL mixed exactness is inexact: 3+4.0i" (m 3+4.0i) "5.0 inexact")
(want "CONTROL an inexact complex: 1.0+1.0i" (m 1.0+1.0i) "1.4142135623730951 inexact")
(want "CONTROL an inexact complex: 0.0+2.0i" (m 0.0+2.0i) "2.0 inexact")
(want "CONTROL an inexact complex: 0.0+0.0i" (m 0.0+0.0i) "0.0 inexact")
(want "CONTROL an inexact complex: -0.0-0.0i" (m -0.0-0.0i) "0.0 inexact")
(want "an inexact complex, scaled down: 1e200+1e200i" (m 1e200+1e200i) "1.414213562373095e200 inexact")
(want "an inexact complex, scaled up: 1e-200+1e-200i" (m 1e-200+1e-200i) "1.414213562373095e-200 inexact")
(want "an inexact complex, scaled down: 1e308+1e308i" (m 1e308+1e308i) "1.4142135623730951e308 inexact")
(want "an inexact complex, scaled up: 5e-324+5e-324i" (m 5e-324+5e-324i) "5e-324 inexact")
(want "an inexact complex, scaled down: 3e200+4e200i" (m 3e200+4e200i) "4.9999999999999995e200 inexact")
(want "an inexact complex, scaled up: 3e-200+4e-200i" (m 3e-200+4e-200i) "5e-200 inexact")
(want "an inexact complex at the top of the range: 1.7976931348623157e308+1e292i"
      (m 1.7976931348623157e308+1e292i)
      "1.7976931348623157e308 inexact")
(want "an infinity beats a NaN: +inf.0+nan.0i" (m +inf.0+nan.0i) "+inf.0 inexact")
(want "an infinity beats a NaN: +nan.0+inf.0i" (m +nan.0+inf.0i) "+inf.0 inexact")
(want "CONTROL a NaN without an infinity: +nan.0+1.0i" (m +nan.0+1.0i) "+nan.0 inexact")
(want "CONTROL an infinity: -inf.0+1.0i" (m -inf.0+1.0i) "+inf.0 inexact")
(want "not a number: 'a" (m 'a) '(raised assertion magnitude a))
(want "not a number: \"5\"" (m "5") '(raised assertion magnitude "5"))

(display (if (null? fails) #t (reverse fails)))
