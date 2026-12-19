;; expect: #t
;; gcd and lcm as R6RS defines them (ledger R136, R137, R138), at run time: any number of arguments, each checked to
;; be an integer, the answer inexact when an argument is, and lcm of a zero.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m71-2026-12-19.md, the ruling):
;;   gcd and lcm take any number of arguments: (gcd) is 0 and (lcm) is 1.
;;   An argument that is not an integer raises &assertion, who gcd or lcm, with that argument as the irritant.
;;   The answer is computed on the arguments' exact values, and is inexact when any argument is.
;;   lcm with a zero argument is 0, or 0.0 when any argument is inexact.
;;
;; Every expected answer is Chez 10.1.0's (cells-r1/derive.chez.out in the M71 archive).  A number irritant is
;; compared as its printed text, so that a NaN compares by its text and not by eqv?.
;;
;; This file reaches any count other than two through apply or a procedure value, never by a direct call: on the tree
;; before the change a direct (gcd) does not compile, and that is the other file's row
;; (gcd-and-lcm-direct-calls-take-any-count.ss).  The infinities and NaN are a third file's rows
;; (gcd-and-lcm-refuse-infinities-and-nan.ss), since before the change they never return.
;;
;; The CONTROL rows are answers that master 9eb3119 already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (9eb3119) every row but the CONTROL rows fails: another count is refused, a
;; non-integer is answered or refused with another who, an inexact zero leaves the answer exact, lcm of an inexact zero
;; is an exact 0, and the gcd of two large doubles goes through a remainder that is 0.0 past 2^53.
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
;; exact powers, n >= 0
(define (pow b n)
  (let loop ((i 0) (acc 1))
    (if (= i n) acc (loop (+ i 1) (* acc b)))))
;; gcd and lcm as procedure values, so the compiler cannot check a count at the call
(define gcd-value gcd)
(define lcm-value lcm)

(want "no argument: gcd" (r (lambda () (apply gcd '()))) "0 exact")
(want "no argument: lcm" (r (lambda () (apply lcm '()))) "1 exact")
(want "one argument: gcd -12" (r (lambda () (apply gcd '(-12)))) "12 exact")
(want "one argument: lcm -12" (r (lambda () (apply lcm '(-12)))) "12 exact")
(want "one inexact argument: gcd -4.0" (r (lambda () (apply gcd '(-4.0)))) "4.0 inexact")
(want "one inexact zero: gcd -0.0" (r (lambda () (apply gcd '(-0.0)))) "0.0 inexact")
(want "three arguments: gcd 12 18 27" (r (lambda () (apply gcd '(12 18 27)))) "3 exact")
(want "three arguments: lcm 2 3 4" (r (lambda () (apply lcm '(2 3 4)))) "12 exact")
(want "three arguments, one inexact: lcm 2.0 3 4" (r (lambda () (apply lcm '(2.0 3 4)))) "12.0 inexact")
(want "three zeros: gcd 0 0 0" (r (lambda () (apply gcd '(0 0 0)))) "0 exact")
(want "a procedure value, three arguments: gcd 12 18 27" (r (lambda () (gcd-value 12 18 27))) "3 exact")
(want "a procedure value, one argument: lcm 7" (r (lambda () (lcm-value 7))) "7 exact")
(want "CONTROL a procedure value, two arguments: gcd 12 18" (r (lambda () (gcd-value 12 18))) "6 exact")

(want "not an integer: gcd 1.5 2" (r (lambda () (gcd 1.5 2))) '(raised assertion gcd "1.5"))
(want "not an integer, the second argument: gcd 2 1.5" (r (lambda () (gcd 2 1.5))) '(raised assertion gcd "1.5"))
(want "not an integer, the only argument: gcd 1.5" (r (lambda () (apply gcd '(1.5))))
      '(raised assertion gcd "1.5"))
(want "not an integer: lcm 1/2 3" (r (lambda () (lcm 1/2 3))) '(raised assertion lcm "1/2"))
(want "not a number: gcd 'a 2" (r (lambda () (gcd 'a 2))) '(raised assertion gcd a))
(want "CONTROL not a number: lcm \"4\" 2" (r (lambda () (lcm "4" 2))) '(raised assertion lcm "4"))
(want "not real: gcd 2+3i 4" (r (lambda () (gcd 2+3i 4))) '(raised assertion gcd "2+3i"))

(want "an inexact zero makes the answer inexact: gcd -0.0 4" (r (lambda () (gcd -0.0 4))) "4.0 inexact")
(want "an inexact zero makes the answer inexact: gcd 4 -0.0" (r (lambda () (gcd 4 -0.0))) "4.0 inexact")
(want "CONTROL gcd 0 -4.0" (r (lambda () (gcd 0 -4.0))) "4.0 inexact")
(want "CONTROL gcd 0.0 0" (r (lambda () (gcd 0.0 0))) "0.0 inexact")
(want "CONTROL gcd 32.0 -36" (r (lambda () (gcd 32.0 -36))) "4.0 inexact")
(want "the gcd of two large doubles' exact values: gcd 1e300 1e200" (r (lambda () (gcd 1e300 1e200)))
      "3.3992831540273094e184 inexact")
(want "CONTROL lcm 32.0 -36" (r (lambda () (lcm 32.0 -36))) "288.0 inexact")
(want "CONTROL lcm -2.0 3.0" (r (lambda () (lcm -2.0 3.0))) "6.0 inexact")
(want "CONTROL lcm 1e300 3.0" (r (lambda () (lcm 1e300 3.0))) "1e300 inexact")

(want "lcm of an inexact zero: lcm 0 4.0" (r (lambda () (lcm 0 4.0))) "0.0 inexact")
(want "lcm of an inexact zero: lcm 0.0 4" (r (lambda () (lcm 0.0 4))) "0.0 inexact")
(want "lcm of an inexact zero: lcm -0.0 4.0" (r (lambda () (lcm -0.0 4.0))) "0.0 inexact")
(want "lcm of an inexact zero: lcm 4.0 -0.0" (r (lambda () (lcm 4.0 -0.0))) "0.0 inexact")
(want "lcm of an inexact zero: lcm 0.0 0" (r (lambda () (lcm 0.0 0))) "0.0 inexact")
(want "lcm of an inexact zero: lcm -0.0 -0.0" (r (lambda () (lcm -0.0 -0.0))) "0.0 inexact")
(want "CONTROL lcm 0 4" (r (lambda () (lcm 0 4))) "0 exact")
(want "CONTROL lcm 0 0" (r (lambda () (lcm 0 0))) "0 exact")
(want "CONTROL gcd 0 0" (r (lambda () (gcd 0 0))) "0 exact")

(want "CONTROL gcd 32 -36" (r (lambda () (gcd 32 -36))) "4 exact")
(want "CONTROL lcm 32 -36" (r (lambda () (lcm 32 -36))) "288 exact")
(want "CONTROL gcd -4 -6" (r (lambda () (gcd -4 -6))) "2 exact")
(want "CONTROL lcm -4 -6" (r (lambda () (lcm -4 -6))) "12 exact")
(want "CONTROL gcd 2^100 6^50" (r (lambda () (gcd (pow 2 100) (pow 6 50)))) (t (pow 2 50)))
(want "CONTROL lcm 2^100 3" (r (lambda () (lcm (pow 2 100) 3))) (t (* 3 (pow 2 100))))
(want "CONTROL a ratio is reduced: 6/4" (r (lambda () (/ 6 4))) "3/2 exact")
(want "CONTROL a ratio is reduced: 1/3 + 1/6" (r (lambda () (+ 1/3 1/6))) "1/2 exact")
(want "CONTROL a ratio is reduced: -10/-4" (r (lambda () (/ -10 -4))) "5/2 exact")

(display (if (null? fails) #t (reverse fails)))
