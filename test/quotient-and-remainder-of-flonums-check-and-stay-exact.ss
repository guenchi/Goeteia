;; expect: #t
;; quotient and remainder when a flonum is involved (ledger R139, R140), at run time.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m72-2026-12-19.md, the ruling):
;;   remainder is computed on the arguments' exact values and made inexact when either is, so it stays exact past
;;     2^53 and a zero remainder is 0.0, whatever the signs.
;;   quotient of flonums is unchanged: the truncation of the rounded division, as Chez's.
;;   An argument that is not an integer (7.5, an infinity, a NaN, 1/2, a complex number, a non-number) raises
;;     &assertion, who quotient or remainder, with that argument as the irritant.
;;   A zero divisor, exact or inexact, raises &assertion with the zero as the irritant.
;;
;; Every expected answer is Chez 10.1.0's (cells-r1/chez-m72.out, measured before this file was written).  A number
;; irritant is compared as its printed text, so that a NaN compares by its text and not by eqv?.
;;
;; The CONTROL rows are answers that master 379583d already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (379583d) every row but the CONTROL rows fails: a remainder past 2^53 is 0.0, a
;; non-integer, an infinity or a NaN is answered, and every refusal carries no irritant.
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
(define (irr x) (if (number? x) (number->string x) x))
(define (t x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))
(define (r thunk)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (irr (car (condition-irritants e)))))))
    (t (thunk))))

(want "remainder past 2^53: 1e20 3.0" (r (lambda () (remainder 1e20 3.0))) "1.0 inexact")
(want "remainder past 2^53: -1e20 3.0" (r (lambda () (remainder -1e20 3.0))) "-1.0 inexact")
(want "remainder past 2^53: 1e20 -3.0" (r (lambda () (remainder 1e20 -3.0))) "1.0 inexact")
(want "remainder past 2^53: -1e20 -3.0" (r (lambda () (remainder -1e20 -3.0))) "-1.0 inexact")
(want "remainder past 2^53: 1e22 7.0" (r (lambda () (remainder 1e22 7.0))) "4.0 inexact")
(want "remainder past 2^53: 1e300 1e200" (r (lambda () (remainder 1e300 1e200))) "8.009687761905915e199 inexact")
(want "remainder past 2^53: -1e300 1e200" (r (lambda () (remainder -1e300 1e200))) "-8.009687761905915e199 inexact")
(want "remainder past 2^53: 2.7021597764222972e16 3.0" (r (lambda () (remainder 2.7021597764222972e16 3.0)))
      "2.0 inexact")
(want "remainder past 2^53: -2.7021597764222972e16 3.0" (r (lambda () (remainder -2.7021597764222972e16 3.0)))
      "-2.0 inexact")
(want "remainder past 2^53, an exact divisor: 1e20 3" (r (lambda () (remainder 1e20 3))) "1.0 inexact")
(want "remainder past 2^53, an exact dividend: 10^20 3.0" (r (lambda () (remainder 100000000000000000000 3.0)))
      "1.0 inexact")
(want "CONTROL a zero remainder past 2^53: 2.7021597764222976e16 3.0"
      (r (lambda () (remainder 2.7021597764222976e16 3.0))) "0.0 inexact")
(want "CONTROL a zero remainder past 2^53: -2.7021597764222976e16 3.0"
      (r (lambda () (remainder -2.7021597764222976e16 3.0))) "0.0 inexact")
(want "CONTROL a zero remainder: -6.0 3.0" (r (lambda () (remainder -6.0 3.0))) "0.0 inexact")
(want "CONTROL a zero remainder: 6.0 -3.0" (r (lambda () (remainder 6.0 -3.0))) "0.0 inexact")
(want "CONTROL a zero remainder: -6.0 -3.0" (r (lambda () (remainder -6.0 -3.0))) "0.0 inexact")
(want "CONTROL a zero remainder: -0.0 2.0" (r (lambda () (remainder -0.0 2.0))) "0.0 inexact")
(want "CONTROL remainder 7.0 2.0" (r (lambda () (remainder 7.0 2.0))) "1.0 inexact")
(want "CONTROL remainder -7.0 2.0" (r (lambda () (remainder -7.0 2.0))) "-1.0 inexact")
(want "CONTROL remainder 7 2.0" (r (lambda () (remainder 7 2.0))) "1.0 inexact")
(want "CONTROL remainder 7.0 2" (r (lambda () (remainder 7.0 2))) "1.0 inexact")
(want "CONTROL quotient past 2^53, the rounded kind: 1e20 3.0" (r (lambda () (quotient 1e20 3.0)))
      "3.333333333333333e19 inexact")
(want "CONTROL quotient 7.0 2.0" (r (lambda () (quotient 7.0 2.0))) "3.0 inexact")
(want "CONTROL quotient -7.0 2.0" (r (lambda () (quotient -7.0 2.0))) "-3.0 inexact")
(want "CONTROL quotient -0.0 2.0" (r (lambda () (quotient -0.0 2.0))) "-0.0 inexact")
(want "CONTROL quotient 7 2.0" (r (lambda () (quotient 7 2.0))) "3.0 inexact")

(want "not an integer: quotient 7.5 2.0" (r (lambda () (quotient 7.5 2.0))) '(raised assertion quotient "7.5"))
(want "not an integer: remainder 7.5 2.0" (r (lambda () (remainder 7.5 2.0))) '(raised assertion remainder "7.5"))
(want "not an integer, the divisor: quotient 2.0 7.5" (r (lambda () (quotient 2.0 7.5)))
      '(raised assertion quotient "7.5"))
(want "not an integer, the divisor: remainder 2.0 7.5" (r (lambda () (remainder 2.0 7.5)))
      '(raised assertion remainder "7.5"))
(want "an infinity: quotient +inf.0 2.0" (r (lambda () (quotient +inf.0 2.0))) '(raised assertion quotient "+inf.0"))
(want "an infinity: remainder -inf.0 2.0" (r (lambda () (remainder -inf.0 2.0)))
      '(raised assertion remainder "-inf.0"))
(want "a NaN: quotient +nan.0 2.0" (r (lambda () (quotient +nan.0 2.0))) '(raised assertion quotient "+nan.0"))
(want "a NaN: remainder +nan.0 2.0" (r (lambda () (remainder +nan.0 2.0))) '(raised assertion remainder "+nan.0"))
(want "an infinite divisor: quotient 7.0 +inf.0" (r (lambda () (quotient 7.0 +inf.0)))
      '(raised assertion quotient "+inf.0"))
(want "an infinite divisor: remainder 7.0 -inf.0" (r (lambda () (remainder 7.0 -inf.0)))
      '(raised assertion remainder "-inf.0"))
(want "a NaN divisor: remainder 7.0 +nan.0" (r (lambda () (remainder 7.0 +nan.0)))
      '(raised assertion remainder "+nan.0"))

(want "a zero divisor is the irritant: quotient 7.0 0" (r (lambda () (quotient 7.0 0))) '(raised assertion quotient "0"))
(want "a zero divisor is the irritant: remainder 7.0 0" (r (lambda () (remainder 7.0 0)))
      '(raised assertion remainder "0"))
(want "a zero divisor is the irritant: quotient 7 0.0" (r (lambda () (quotient 7 0.0)))
      '(raised assertion quotient "0.0"))
(want "a zero divisor is the irritant: remainder 7 0.0" (r (lambda () (remainder 7 0.0)))
      '(raised assertion remainder "0.0"))
(want "a zero divisor is the irritant: quotient 7.0 -0.0" (r (lambda () (quotient 7.0 -0.0)))
      '(raised assertion quotient "-0.0"))
(want "a zero divisor is the irritant: quotient 7 0" (r (lambda () (quotient 7 0))) '(raised assertion quotient "0"))
(want "a zero divisor is the irritant: remainder 7 0" (r (lambda () (remainder 7 0))) '(raised assertion remainder "0"))

(want "not an integer, exact: quotient 1/2 3" (r (lambda () (quotient 1/2 3))) '(raised assertion quotient "1/2"))
(want "not an integer, exact: remainder 1/2 3" (r (lambda () (remainder 1/2 3))) '(raised assertion remainder "1/2"))
(want "not an integer, the exact divisor: quotient 3 1/2" (r (lambda () (quotient 3 1/2)))
      '(raised assertion quotient "1/2"))
(want "not a number: remainder 'a 2" (r (lambda () (remainder 'a 2))) '(raised assertion remainder a))
(want "not real: quotient 2+3i 4" (r (lambda () (quotient 2+3i 4))) '(raised assertion quotient "2+3i"))
(want "not a number, the divisor: remainder 4 \"2\"" (r (lambda () (remainder 4 "2"))) '(raised assertion remainder "2"))

(display (if (null? fails) #t (reverse fails)))
