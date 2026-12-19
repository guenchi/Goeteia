;; expect: #t
;; sqrt's exact roots and its range (ledger R132), and abs of -0.0 (ledger R133), at run time.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m70-2026-12-19.md, the ruling):
;;   An exact non-negative rational whose numerator and denominator are squares has an exact root; any other exact
;;     one an inexact root, taken after an exact scaling by a power of four, so 2^1201 and 2^-1201 neither overflow nor
;;     underflow on the way.
;;   An exact negative rational gives the root of its absolute value times i, exact when that root is exact.
;;   A flonum is unchanged.  A non-number raises &assertion, who sqrt.
;;   abs of a flonum is its flabs, so (abs -0.0) is 0.0, and so is (gcd -0.0 -0.0).
;;
;; Every expected answer is Chez 10.1.0's (cells-r1/probes/derive.chez.out in the M70 archive).  An exact or complex
;; answer is compared as goeteia writes the value Chez answers, built here with exact arithmetic or make-rectangular,
;; since Chez writes an exact imaginary root as 0+2i.  The inexact rows are on arguments where the ruled method and
;; Chez agree: Chez's own small regime, or a power of two times a small exact value, where the scaling is exact.
;;
;; The CONTROL rows are answers that master 4b2fc15 already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (4b2fc15) every row but the CONTROL rows fails: no root is exact, the far arguments
;; overflow or underflow, and (abs -0.0) is -0.0.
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
(define (r thunk)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (car (condition-irritants e))))))
    (t (thunk))))
;; exact powers: 2^n for any integer n, and 3^n for n >= 0
(define (pow2 n)
  (if (< n 0)
      (/ 1 (pow2 (- 0 n)))
      (let loop ((i 0) (acc 1))
        (if (= i n) acc (loop (+ i 1) (* acc 2))))))
(define (pow3 n)
  (let loop ((i 0) (acc 1))
    (if (= i n) acc (loop (+ i 1) (* acc 3)))))

(want "an exact root: 0" (r (lambda () (sqrt 0))) "0 exact")
(want "an exact root: 25" (r (lambda () (sqrt 25))) "5 exact")
(want "an exact root: 9/4" (r (lambda () (sqrt 9/4))) "3/2 exact")
(want "an exact root: 1/4" (r (lambda () (sqrt 1/4))) "1/2 exact")
(want "an exact root, in lowest terms: 8/18" (r (lambda () (sqrt 8/18))) "2/3 exact")
(want "an exact root: 2^600" (r (lambda () (sqrt (pow2 600)))) (t (pow2 300)))
(want "an exact root, past the double range: 2^1200" (r (lambda () (sqrt (pow2 1200)))) (t (pow2 600)))
(want "an exact root, past the double range: 2^2048" (r (lambda () (sqrt (pow2 2048)))) (t (pow2 1024)))
(want "an exact root, below the double range: 2^-1200" (r (lambda () (sqrt (pow2 -1200)))) (t (pow2 -600)))
(want "an exact root, below the double range: 2^-2200" (r (lambda () (sqrt (pow2 -2200)))) (t (pow2 -1100)))
(want "an exact root: 3^200" (r (lambda () (sqrt (pow3 200)))) (t (pow3 100)))
(want "CONTROL no exact root: 2" (r (lambda () (sqrt 2))) "1.4142135623730951 inexact")
(want "CONTROL no exact root: 1/3" (r (lambda () (sqrt 1/3))) "0.5773502691896257 inexact")
(want "CONTROL no exact root: 2^601" (r (lambda () (sqrt (pow2 601)))) "2.8808039047741495e90 inexact")
(want "no exact root, and no overflow on the way: 2^1201" (r (lambda () (sqrt (pow2 1201))))
      "5.8683011947898095e180 inexact")
(want "no exact root, and no underflow on the way: 2^-1201" (r (lambda () (sqrt (pow2 -1201))))
      "1.7040706787304193e-181 inexact")
(want "CONTROL no exact root, past the double range: 2^2201" (r (lambda () (sqrt (pow2 2201)))) "+inf.0 inexact")
(want "CONTROL no exact root: 3^200+1" (r (lambda () (sqrt (+ (pow3 200) 1)))) "5.153775207320113e47 inexact")
(want "an exact imaginary root: -4" (r (lambda () (sqrt -4))) (t (make-rectangular 0 2)))
(want "an exact imaginary root: -9/4" (r (lambda () (sqrt -9/4))) (t (make-rectangular 0 3/2)))
(want "an exact imaginary root, past the double range: -2^1200" (r (lambda () (sqrt (- 0 (pow2 1200)))))
      (t (make-rectangular 0 (pow2 600))))
(want "CONTROL an inexact imaginary root: -2" (r (lambda () (sqrt -2)))
      (t (make-rectangular 0.0 1.4142135623730951)))
(want "an inexact imaginary root, and no overflow on the way: -2^1201" (r (lambda () (sqrt (- 0 (pow2 1201)))))
      (t (make-rectangular 0.0 5.8683011947898095e180)))
(want "CONTROL a flonum: 25.0" (r (lambda () (sqrt 25.0))) "5.0 inexact")
(want "CONTROL a flonum: -4.0" (r (lambda () (sqrt -4.0))) (t (make-rectangular 0.0 2.0)))
(want "CONTROL a flonum: -0.0" (r (lambda () (sqrt -0.0))) "-0.0 inexact")
(want "CONTROL a flonum: +inf.0" (r (lambda () (sqrt +inf.0))) "+inf.0 inexact")
(want "CONTROL a flonum: -inf.0" (r (lambda () (sqrt -inf.0))) (t (make-rectangular 0.0 +inf.0)))
(want "CONTROL a flonum: +nan.0" (r (lambda () (sqrt +nan.0))) "+nan.0 inexact")
(want "CONTROL a flonum: 2.0" (r (lambda () (sqrt 2.0))) "1.4142135623730951 inexact")
(want "CONTROL not a number: 'a" (r (lambda () (sqrt 'a))) '(raised assertion sqrt a))
(want "abs of -0.0 is 0.0" (r (lambda () (abs -0.0))) "0.0 inexact")
(want "CONTROL abs: -5" (r (lambda () (abs -5))) "5 exact")
(want "CONTROL abs: -1/2" (r (lambda () (abs -1/2))) "1/2 exact")
(want "CONTROL abs: -inf.0" (r (lambda () (abs -inf.0))) "+inf.0 inexact")
(want "CONTROL abs: +nan.0" (r (lambda () (abs +nan.0))) "+nan.0 inexact")
(want "CONTROL abs: -2^100" (r (lambda () (abs (- 0 (pow2 100))))) (t (pow2 100)))
(want "CONTROL abs: -2.5" (r (lambda () (abs -2.5))) "2.5 inexact")
(want "gcd of two negative zeros is 0.0" (r (lambda () (gcd -0.0 -0.0))) "0.0 inexact")
(want "CONTROL gcd: -4 6" (r (lambda () (gcd -4 6))) "2 exact")
(want "CONTROL gcd: 0.0 4.0" (r (lambda () (gcd 0.0 4.0))) "4.0 inexact")

(display (if (null? fails) #t (reverse fails)))
