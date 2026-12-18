;; expect: #t
;; Polar literals read when the program compiles (ledger R120, R131).  Stage0 reads the source with Chez's reader and
;; stage1 with the prelude's, so this is where the two readers meet the same polar texts; the runner's cross-host
;; compare tells whether they made the same program.
;;
;; Only the kinds that give the same constant on both hosts are here (archive/goeteia-m68-2026-12-18.md, ruling 3):
;; an exact 0 angle (the magnitude itself), an exact 0 magnitude (exact 0), an infinite or NaN angle (NaN parts), and
;; an infinite magnitude at angles where goeteia's cos and sin have libm's signs (PRE-READ.md, section 4).  Every other
;; polar literal is read with the C library's sin and cos at stage0 and with goeteia's at stage1, so its constant can
;; differ (R131) and the cross-host compare would see it; those texts are read at run time in
;; string-to-number-and-read-take-polar-notation.ss instead.  NaN parts compile alike because the compiler writes
;; every NaN as the canonical 7ff8... (test/flonum-literal-bits.ss).
;;
;; The expected texts are Chez 10.1.0's (cells-r1/probes/p-texts.chez.out in the M68 archive).  The CONTROL row is a
;; literal both readers already read alike.
;;
;; ON THE TREE BEFORE THE CHANGE (7938e6a): stage0 compiles and runs it, Chez's reader having taken every literal, so
;; that leg is ok; stage1's reader refuses the first prefixed polar literal with a read error, so the stage1 compile
;; fails and the runner stops there for this cell, before the js leg and the cross-host compare.
(import (rnrs))

(define fails '())
(define (want name got expect)
  (unless (equal? got expect)
    (set! fails (cons (list name 'got got 'want expect) fails))))
(define (text x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))

(want "an exact 0 angle: 1@0" (text 1@0) "1 exact")
(want "an exact 0 angle: -1@0" (text -1@0) "-1 exact")
(want "an exact 0 angle: 1.0@0" (text 1.0@0) "1.0 inexact")
(want "an exact 0 angle: 1/2@0" (text 1/2@0) "1/2 exact")
(want "an exact 0 angle: #x10@0" (text #x10@0) "16 exact")
(want "an exact 0 angle: +inf.0@0" (text +inf.0@0) "+inf.0 inexact")
(want "an exact 0 angle: -inf.0@0" (text -inf.0@0) "-inf.0 inexact")
(want "an exact 0 angle: +nan.0@0" (text +nan.0@0) "+nan.0 inexact")
(want "an exact 0 angle: 1.5|53@0" (text 1.5|53@0) "1.5 inexact")
(want "an exact 0 angle: #e1@0" (text #e1@0) "1 exact")
(want "an exact 0 angle: #e1@0.0" (text #e1@0.0) "1 exact")
(want "an exact 0 angle: #e1.5@0" (text #e1.5@0) "3/2 exact")
(want "an exact 0 angle: 1e99999@0" (text 1e99999@0) "+inf.0 inexact")
(want "an exact 0 magnitude: 0@2" (text 0@2) "0 exact")
(want "an exact 0 magnitude: 0@2.0" (text 0@2.0) "0 exact")
(want "an exact 0 magnitude: 0@+inf.0" (text 0@+inf.0) "0 exact")
(want "an exact 0 magnitude: 0@+nan.0" (text 0@+nan.0) "0 exact")
(want "an exact 0 magnitude: -0@2" (text -0@2) "0 exact")
(want "an exact 0 magnitude: #e0@2" (text #e0@2) "0 exact")
(want "an infinite angle: 1@+inf.0" (text 1@+inf.0) "+nan.0+nan.0i inexact")
(want "an infinite angle: 1@-inf.0" (text 1@-inf.0) "+nan.0+nan.0i inexact")
(want "a NaN angle: 1@+nan.0" (text 1@+nan.0) "+nan.0+nan.0i inexact")
(want "an angle past the exponent limit: 1@1e99999" (text 1@1e99999) "+nan.0+nan.0i inexact")
(want "an infinite magnitude, signs only: +inf.0@1" (text +inf.0@1) "+inf.0+inf.0i inexact")
(want "a magnitude past the exponent limit, signs only: 1e99999@2" (text 1e99999@2) "-inf.0+inf.0i inexact")
(want "an infinite magnitude at an inexact 0 angle: +inf.0@0.0" (text +inf.0@0.0) "+inf.0+nan.0i inexact")
(want "CONTROL a rectangular literal" (text 1+2i) "1+2i exact")

(display (if (null? fails) #t (reverse fails)))
