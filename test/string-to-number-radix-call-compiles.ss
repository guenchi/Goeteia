;; expect: #t
;; string->number called with a radix, written out in the source: the compiler takes a call with two arguments
;; (ledger R115).  The rows themselves are in string-to-number-and-read-take-r6rs-number-syntax.ss, which calls
;; through apply; this cell is about the calls as written, and about a first argument that is not a string, which
;; that cell cannot hold: on the tree before the change such a call traps ("illegal cast") instead of raising, and a
;; trap would end the whole program there.
;;
;; A bad radix and a first argument that is not a string are refused at run time, with &assertion, who
;; string->number, the bad argument as the first irritant; the first argument is checked first.
;;
;; ON THE TREE BEFORE THE CHANGE (05adbb5) string->number takes one argument and the compiler refuses the calls with
;; two ("wrong argument count"), so this cell does not compile; it is red on every leg.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (refusal thunk)
  (guard (e (#t (list (assertion-violation? e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (car (condition-irritants e))))))
    (thunk)
    'returned))

(want "CONTROL a call with one argument" (string->number "255") 255)
(want "a call with two arguments" (string->number "ff" 16) 255)
(want "a prefix in the text overrides the radix" (string->number "#b101" 16) 5)
(want "a call with two arguments whose text is not a number" (string->number "12" 2) #f)
(want "a bad radix is refused when it runs"
      (refusal (lambda () (string->number "10" 3)))
      (list #t 'string->number 3))
(want "a first argument that is not a string is refused"
      (refusal (lambda () (string->number 'x)))
      (list #t 'string->number 'x))
(want "a first argument that is not a string is refused before a bad radix"
      (refusal (lambda () (string->number 'x 3)))
      (list #t 'string->number 'x))

(display (if (null? fails) #t (reverse fails)))
