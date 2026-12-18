;; expect: #t
;; The number printers -- number->string with one argument, with a radix
;; and through apply, and display -- call the prelude's own procedures,
;; never a program's definition of the same name.
;;
;; This program excludes from (rnrs) every procedure the sign test of a
;; complex number's imaginary part calls (<, flonum?, fixnum->flonum,
;; fl=?, fl<?, fl- and fl/) and defines each one with a number of
;; parameters that no call in the printers has.  A call from anywhere the
;; printers reach that meant the prelude's procedure but reached this
;; program's is then refused as a wrong argument count when the program
;; compiles, so the cell cannot pass by a coincidence of values.  The
;; test also uses not, which is left out: it is a core form, and the
;; compiler refuses a program's definition of it.
;;
;; M65 met this as a defect.  The sign test was first written as a
;; prelude macro, and a prelude macro's template resolves in the
;; program's scope (ledger R118): with a < of one parameter in the
;; program, the decimal printer's (< x 0) did not compile.  The test is
;; now written out in the decimal printer and is a procedure for the
;; radix printer, and both are code the prelude wrote, which the prelude's
;; scope closes over.  This cell reaches both printers.
;;
;; The texts are those of number-to-string-takes-a-radix.ss, derived in
;; Chez 10.1.0; "1+10i", "-FF" and the CONTROL texts were derived there
;; the same way.
;;
;; The cell's own code uses no macro and no derived form (only define,
;; set!, if, lambda and quote), so that it calls none of the names it
;; redefines.  It has no guard either: guard is a prelude macro.  A row
;; that raises stops the program, which reads as a red cell.
;;
;; The CONTROL rows are one-argument calls whose text must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (ab79458) number->string takes one
;; argument and the compiler refuses the calls with two ("wrong argument
;; count"), so this cell does not compile; it is red on every leg.
(import (except (rnrs) < flonum? fixnum->flonum fl=? fl<? fl- fl/))

(define (< x) 'the-programs)
(define (flonum?) 'the-programs)
(define (fixnum->flonum) 'the-programs)
(define (fl=? x) 'the-programs)
(define (fl<? x) 'the-programs)
(define (fl- a b c) 'the-programs)
(define (fl/ a b c) 'the-programs)

(define fails '())
(define (want name got expect)
  (if (equal? got expect)
      #f
      (set! fails (cons (list name 'got got 'want expect) fails))))
(define (displayed z)
  (call-with-string-output-port (lambda (p) (display z p))))

;; ---- one argument: the decimal printer ----
(want "CONTROL 1+2i" (number->string (make-rectangular 1 2)) "1+2i")
(want "CONTROL 1-2i" (number->string (make-rectangular 1 -2)) "1-2i")
(want "an imaginary part of -0.0 carries its own sign"
      (number->string (make-rectangular 1.5 -0.0)) "1.5-0.0i")
(want "an imaginary part of +nan.0 is not given a second plus"
      (number->string (make-rectangular 0.0 +nan.0)) "0.0+nan.0i")
(want "CONTROL display of 1+2i" (displayed (make-rectangular 1 2)) "1+2i")
(want "display of 1.5-0.0i" (displayed (make-rectangular 1.5 -0.0)) "1.5-0.0i")

;; ---- a radix, the calls written out: the radix printer ----
(want "255 in radix 16" (number->string 255 16) "FF")
(want "-255/16 in radix 16" (number->string -255/16 16) "-FF/10")
(want "1.5 in radix 2" (number->string 1.5 2) "#i11/10")
(want "-0.0 in radix 2" (number->string -0.0 2) "#i-0")
(want "an exact complex 1+2i in radix 2"
      (number->string (make-rectangular 1 2) 2) "1+10i")
(want "an exact complex 0-1i in radix 8"
      (number->string (make-rectangular 0 -1) 8) "0-1i")
(want "an inexact complex with -0.0 imaginary in radix 2"
      (number->string (make-rectangular 1.5 -0.0) 2) "#i11/10-0i")
(want "an inexact complex with +inf.0 imaginary in radix 2"
      (number->string (make-rectangular 1.0 +inf.0) 2) "#i1+inf.0i")
(want "an inexact complex with a NaN real in radix 8"
      (number->string (make-rectangular +nan.0 1.0) 8) "#i+nan.0+1i")

;; ---- number->string as a value ----
(want "apply with a radix" (apply number->string (list -255 16)) "-FF")
(want "CONTROL apply with one argument"
      (apply number->string (list (make-rectangular 1 -2))) "1-2i")

(display (if (null? fails) #t (reverse fails)))
