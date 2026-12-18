;; expect: #t
;; number->string called with a radix, and with a precision, written out
;; in the source: the compiler takes a call with two arguments and one
;; with three (ledger R113).  The rows themselves are in
;; number-to-string-takes-a-radix.ss, which calls through apply; this
;; cell is about the calls as written.
;;
;; A call with three arguments is refused at run time, with
;; &implementation-restriction, who number->string, the precision as the
;; first irritant -- not at compile time, since R6RS names the argument.
;;
;; ON THE TREE BEFORE THE CHANGE (ab79458) number->string takes one
;; argument and the compiler refuses the call with two ("wrong argument
;; count"), so this cell does not compile; it is red on every leg.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))

(want "CONTROL a call with one argument" (number->string 255) "255")
(want "a call with two arguments, exact" (number->string 255 16) "FF")
(want "a call with two arguments, inexact" (number->string 1.5 2) "#i11/10")
(want "a call with two arguments in radix 10" (number->string 1.5 10) "1.5")
(want "a call with three arguments is refused when it runs"
      (guard (e (#t (list (implementation-restriction-violation? e)
                          (and (who-condition? e) (condition-who e))
                          (and (irritants-condition? e)
                               (pair? (condition-irritants e))
                               (car (condition-irritants e))))))
        (number->string 1.5 10 53))
      (list #t 'number->string 53))

(display (if (null? fails) #t (reverse fails)))
