;; expect: #t
;; Number literals in the source, read when the program compiles (ledger R115, R117, R119).  Stage0 reads the source
;; with Chez's reader and stage1 with the prelude's read, so this is the cell where the two readers meet the same
;; texts.  Each literal is checked by its value's text; the runner's cross-host compare then tells whether the two
;; readers made the same program.  The texts are Chez 10.1.0's (cells-r1/derive.out in the M66 archive).
;;
;; The CONTROL rows are literals that both readers already read alike.
;;
;; ON THE TREE BEFORE THE CHANGE (05adbb5): stage0 compiles and runs it, Chez's reader having taken every literal, so
;; that leg is ok; stage1's reader refuses #x1+2i with a lexical error, so the stage1 compile fails and the runner
;; stops there for this cell, before the js leg and the cross-host compare.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (text x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))

(want "a hex complex" (text #x1+2i) "1+2i exact")
(want "an infinite imaginary part" (text 1.0+inf.0i) "1.0+inf.0i inexact")
(want "both parts non-finite" (text +inf.0+nan.0i) "+inf.0+nan.0i inexact")
(want "a pure imaginary +inf.0" (text +inf.0i) "0.0+inf.0i inexact")
(want "a binary infinity" (text #b+inf.0) "+inf.0 inexact")
(want "an exponent sign inside the imaginary part" (text 1+2e-3i) "1.0+0.002i inexact")
(want "M65 radix 2, -0.0 imaginary" (text #b#i11/10-0i) "1.5-0.0i inexact")
(want "a hex +i" (text #x+i) "0+1i exact")
(want "CONTROL a prefixed exact literal" (text #e1.5) "3/2 exact")
(want "CONTROL a hex literal" (text #x10) "16 exact")

(display (if (null? fails) #t (reverse fails)))
