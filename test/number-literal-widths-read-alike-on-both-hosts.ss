;; expect: #t
;; Number literals with a mantissa width, and past the exponent limit, read when the program compiles (ledger R121,
;; R122).  Stage0 reads the source with Chez's reader and stage1 with the prelude's, so this is the cell where the two
;; readers meet the same texts; the runner's cross-host compare tells whether they made the same program.  That is
;; why a width narrows the precision exactly as Chez narrows it (the ruling's reversal): `0.1|24` must be the same
;; constant on both hosts.  The texts are Chez 10.1.0's (cells-r1/derive.out in the M67 archive), printed as goeteia
;; prints them, with no width.
;;
;; The CONTROL row is a literal both readers already read alike.
;;
;; ON THE TREE BEFORE THE CHANGE (0f6f68a): stage0 compiles and runs it, Chez's reader having taken every literal, so
;; that leg is ok; stage1's reader refuses 1.5|53 (the bar starts a |...| symbol that never ends), so the stage1
;; compile fails and the runner stops there for this cell, before the js leg and the cross-host compare.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (text x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))

(want "a width after a point" (text 1.5|53) "1.5 inexact")
(want "a width narrows: 0.1|24" (text 0.1|24) "0.10000000149011612 inexact")
(want "a width of 0" (text 1.5|0) "0.0 inexact")
(want "a hex width" (text #x1.8|11) "1.5 inexact")
(want "#e with a width" (text #e1.5|53) "3/2 exact")
(want "a width on each part" (text 1.5|53+2|53i) "1.5+2.0i inexact")
(want "a subnormal width" (text 1e-320|24) "1e-320 inexact")
(want "past the limit" (text 1e99999) "+inf.0 inexact")
(want "negative zero past the limit" (text -0e99999) "-0.0 inexact")
(want "small past the limit" (text 1e-99999) "0.0 inexact")
(want "CONTROL an exponent within the limit" (text 1e308) "1e308 inexact")

(display (if (null? fails) #t (reverse fails)))
