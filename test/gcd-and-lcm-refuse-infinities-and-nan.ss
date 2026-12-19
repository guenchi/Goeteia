;; expect: #t
;; gcd and lcm refuse an infinity or a NaN (ledger R138): &assertion, who gcd or lcm, the argument as the irritant.
;;
;; An infinity or a NaN is not an integer, and the ruling (archive/goeteia-m71-2026-12-19.md) checks every argument
;; before anything is computed.  Every expected answer is Chez 10.1.0's (cells-r1/derive.chez.out in the M71 archive).
;; A number irritant is compared as its printed text, so that a NaN compares by its text and not by eqv?.
;;
;; ON THE TREE BEFORE THE CHANGE (9eb3119) this file NEVER ENDS: (remainder +inf.0 2) is a NaN, gcd's loop carries it,
;; and a NaN is never 0.  The runner reports it as TIMEOUT.  This is why these rows are a file of their own.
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

(want "an infinity: gcd +inf.0 2" (r (lambda () (gcd +inf.0 2))) '(raised assertion gcd "+inf.0"))
(want "an infinity, the second argument: gcd 2 +inf.0" (r (lambda () (gcd 2 +inf.0)))
      '(raised assertion gcd "+inf.0"))
(want "a negative infinity: gcd -inf.0 2" (r (lambda () (gcd -inf.0 2))) '(raised assertion gcd "-inf.0"))
(want "a NaN: gcd +nan.0 2" (r (lambda () (gcd +nan.0 2))) '(raised assertion gcd "+nan.0"))
(want "an infinity: lcm +inf.0 2" (r (lambda () (lcm +inf.0 2))) '(raised assertion lcm "+inf.0"))
(want "a NaN: lcm 2.0 +nan.0" (r (lambda () (lcm 2.0 +nan.0))) '(raised assertion lcm "+nan.0"))
(want "an infinity, the third argument: gcd 4 6 +inf.0" (r (lambda () (apply gcd '(4 6 +inf.0))))
      '(raised assertion gcd "+inf.0"))
(want "CONTROL two finite doubles: gcd 4.0 6.0" (r (lambda () (gcd 4.0 6.0))) "2.0 inexact")

(display (if (null? fails) #t (reverse fails)))
