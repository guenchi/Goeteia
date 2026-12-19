;; expect: #t
;; The flonum division family refuses an argument that is not a flonum (ledger R141): fldiv, flmod, fldiv0, flmod0,
;; fldiv-and-mod and fldiv0-and-mod0 raise &assertion, who the procedure, with that argument as the irritant.
;;
;; The ruling is archive/goeteia-m72-2026-12-19.md.  Every expected answer is Chez 10.1.0's (cells-r1/chez-m72.out,
;; measured before this file was written).  A number irritant is compared as its printed text.
;;
;; ON THE TREE BEFORE THE CHANGE (379583d) this file ENDS AT ITS FIRST ROW: an exact numerator reaches fl/, which on
;; wasm traps ("illegal cast") and on js throws ("expected flonum"), so no condition is raised and guard catches
;; nothing.  That is why these rows are a file of their own.  The CONTROL rows give the family flonums, as before.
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
;; a thunk answers one number, or a string it has built from two
(define (r thunk)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (irr (car (condition-irritants e)))))))
    (let ((v (thunk)))
      (if (string? v) v (t v)))))
(define (two thunk)
  (call-with-values thunk (lambda (q m) (string-append (t q) " " (t m)))))

(want "an exact numerator: fldiv 7 2.0" (r (lambda () (fldiv 7 2.0))) '(raised assertion fldiv "7"))
(want "an exact divisor: fldiv 7.0 2" (r (lambda () (fldiv 7.0 2))) '(raised assertion fldiv "2"))
(want "an exact numerator: flmod 7 2.0" (r (lambda () (flmod 7 2.0))) '(raised assertion flmod "7"))
(want "an exact divisor: flmod 7.0 2" (r (lambda () (flmod 7.0 2))) '(raised assertion flmod "2"))
(want "an exact numerator: fldiv0 7 2.0" (r (lambda () (fldiv0 7 2.0))) '(raised assertion fldiv0 "7"))
(want "an exact divisor: fldiv0 7.0 2" (r (lambda () (fldiv0 7.0 2))) '(raised assertion fldiv0 "2"))
(want "an exact numerator: flmod0 7 2.0" (r (lambda () (flmod0 7 2.0))) '(raised assertion flmod0 "7"))
(want "an exact divisor: flmod0 7.0 2" (r (lambda () (flmod0 7.0 2))) '(raised assertion flmod0 "2"))
(want "an exact numerator: fldiv-and-mod 7 2.0" (r (lambda () (two (lambda () (fldiv-and-mod 7 2.0)))))
      '(raised assertion fldiv-and-mod "7"))
(want "an exact divisor: fldiv-and-mod 7.0 2" (r (lambda () (two (lambda () (fldiv-and-mod 7.0 2)))))
      '(raised assertion fldiv-and-mod "2"))
(want "an exact numerator: fldiv0-and-mod0 7 2.0" (r (lambda () (two (lambda () (fldiv0-and-mod0 7 2.0)))))
      '(raised assertion fldiv0-and-mod0 "7"))
(want "an exact divisor: fldiv0-and-mod0 7.0 2" (r (lambda () (two (lambda () (fldiv0-and-mod0 7.0 2)))))
      '(raised assertion fldiv0-and-mod0 "2"))
(want "not a number: fldiv 'a 2.0" (r (lambda () (fldiv 'a 2.0))) '(raised assertion fldiv a))
(want "not a number, the divisor: flmod 7.0 \"2\"" (r (lambda () (flmod 7.0 "2"))) '(raised assertion flmod "2"))
(want "CONTROL fldiv 7.0 2.0" (r (lambda () (fldiv 7.0 2.0))) "3.0 inexact")
(want "CONTROL flmod -7.0 2.0" (r (lambda () (flmod -7.0 2.0))) "1.0 inexact")
(want "CONTROL fldiv0 7.0 2.0" (r (lambda () (fldiv0 7.0 2.0))) "4.0 inexact")
(want "CONTROL flmod0 7.0 2.0" (r (lambda () (flmod0 7.0 2.0))) "-1.0 inexact")
(want "CONTROL fldiv-and-mod -7.5 2.0" (r (lambda () (two (lambda () (fldiv-and-mod -7.5 2.0)))))
      "-4.0 inexact 0.5 inexact")
(want "CONTROL fldiv0-and-mod0 -7.5 2.0" (r (lambda () (two (lambda () (fldiv0-and-mod0 -7.5 2.0)))))
      "-4.0 inexact 0.5 inexact")

(display (if (null? fails) #t (reverse fails)))
