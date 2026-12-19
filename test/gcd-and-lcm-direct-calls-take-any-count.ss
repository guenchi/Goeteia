;; expect: #t
;; gcd and lcm take any number of arguments in a direct call (ledger R137): (gcd) is 0, (lcm) is 1, one argument is
;; its absolute value, and three or more fold.
;;
;; The rows are direct calls, which the compiler checks against the procedure's parameters
;; (archive/goeteia-m71-2026-12-19.md, the ruling).  The same counts through apply and a procedure value are rows of
;; gcd-and-lcm-take-any-count-and-check-their-arguments.ss.  Every expected answer is Chez 10.1.0's
;; (cells-r1/derive.chez.out in the M71 archive).
;;
;; ON THE TREE BEFORE THE CHANGE (9eb3119) this file does not compile: "wrong argument count in: (gcd)" on every leg.
;; The CONTROL row is a two-argument call, which compiles there.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (t x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))

(want "no argument: (gcd)" (t (gcd)) "0 exact")
(want "no argument: (lcm)" (t (lcm)) "1 exact")
(want "one argument: (gcd 12)" (t (gcd 12)) "12 exact")
(want "one argument: (gcd -12)" (t (gcd -12)) "12 exact")
(want "one argument: (lcm -12)" (t (lcm -12)) "12 exact")
(want "one inexact zero: (gcd -0.0)" (t (gcd -0.0)) "0.0 inexact")
(want "three arguments: (gcd 12 18 27)" (t (gcd 12 18 27)) "3 exact")
(want "three arguments: (lcm 2 3 4)" (t (lcm 2 3 4)) "12 exact")
(want "three arguments, one inexact: (lcm 2.0 3 4)" (t (lcm 2.0 3 4)) "12.0 inexact")
(want "three zeros: (gcd 0 0 0)" (t (gcd 0 0 0)) "0 exact")
(want "four arguments: (gcd 120 84 36 18)" (t (gcd 120 84 36 18)) "6 exact")
(want "CONTROL two arguments: (gcd 12 18)" (t (gcd 12 18)) "6 exact")

(display (if (null? fails) #t (reverse fails)))
