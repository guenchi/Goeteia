;; expect: #t
;; make-polar (ledger R124), at run time.  The polar reading of texts is in
;; string-to-number-and-read-take-polar-notation.ss, and the literals in polar-literals-read-alike-on-both-hosts.ss.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m68-2026-12-18.md, ruling 2):
;;   Both arguments must be real numbers; any other argument raises &assertion, who make-polar, with that argument
;;     as the first irritant -- checked before the two rules below, as in Chez ((make-polar 0 +i) raises).
;;   An exact 0 angle answers the magnitude itself; an exact 0 magnitude answers exact 0, whatever the angle.
;;   Otherwise (make-rectangular (* m (cos a)) (* m (sin a))), with goeteia's own cos and sin.
;;
;; The expected answers are Chez 10.1.0's (cells-r1/probes/p-polar-proc.chez.out in the M68 archive), except a
;; general angle, whose expected value is computed here from goeteia's own cos and sin (pol), since goeteia's
;; trigonometry is not libm's (docs/limits.md, "Trigonometric accuracy"; ledger R125).
;;
;; ON THE TREE BEFORE THE CHANGE (7938e6a) make-polar is not bound, so the stage0 compile fails ("unbound variable")
;; and the runner stops there for this cell.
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
(define (text x)
  (string-append (number->string x) (if (exact? x) " exact" " inexact")))
(define (mp m a)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (car (condition-irritants e))))))
    (text (make-polar m a))))
;; goeteia's own m cos a + m sin a i, for a general angle
(define (pol m a)
  (text (make-rectangular (* m (cos a)) (* m (sin a)))))

(want "make-polar is a procedure" (procedure? make-polar) #t)
(want "make-polar through apply" (text (apply make-polar '(1 0))) "1 exact")
(want "an exact 0 angle: (make-polar 1 0)" (mp 1 0) "1 exact")
(want "an exact 0 angle: (make-polar -1 0)" (mp -1 0) "-1 exact")
(want "an exact 0 angle: (make-polar 3/2 0)" (mp 3/2 0) "3/2 exact")
(want "an exact 0 angle: (make-polar 1.0 0)" (mp 1.0 0) "1.0 inexact")
(want "an exact 0 angle: (make-polar +inf.0 0)" (mp +inf.0 0) "+inf.0 inexact")
(want "an exact 0 angle: (make-polar +nan.0 0)" (mp +nan.0 0) "+nan.0 inexact")
(want "an exact 0 magnitude: (make-polar 0 2)" (mp 0 2) "0 exact")
(want "an exact 0 magnitude: (make-polar 0 2.0)" (mp 0 2.0) "0 exact")
(want "an exact 0 magnitude: (make-polar 0 +inf.0)" (mp 0 +inf.0) "0 exact")
(want "an exact 0 magnitude: (make-polar 0 +nan.0)" (mp 0 +nan.0) "0 exact")
(want "an infinite angle: (make-polar 1 +inf.0)" (mp 1 +inf.0) "+nan.0+nan.0i inexact")
(want "an infinite magnitude: (make-polar +inf.0 1)" (mp +inf.0 1) "+inf.0+inf.0i inexact")
(want "a general angle, from goeteia's own cos and sin: (make-polar 1 2)" (mp 1 2) (pol 1 2))
(want "an inexact 0 angle, from goeteia's own cos and sin: (make-polar 2 0.0)" (mp 2 0.0) (pol 2 0.0))
(want "an inexact 0 magnitude, from goeteia's own cos and sin: (make-polar 0.0 2)" (mp 0.0 2) (pol 0.0 2))
(want "a ratio angle, from goeteia's own cos and sin: (make-polar -2 1/3)" (mp -2 1/3) (pol -2 1/3))
(want "not a number: (make-polar 'a 1)" (mp 'a 1) '(raised assertion make-polar a))
(want "not a number: (make-polar 1 'a)" (mp 1 'a) '(raised assertion make-polar a))
(want "not real: (make-polar 1 +i)" (mp 1 +i) '(raised assertion make-polar +i))
(want "not real, before the exact 0 angle rule: (make-polar +i 0)" (mp +i 0) '(raised assertion make-polar +i))
(want "not real, before the exact 0 angle rule: (make-polar 1+2i 0)" (mp 1+2i 0)
      '(raised assertion make-polar 1+2i))
(want "not real, before the exact 0 magnitude rule: (make-polar 0 +i)" (mp 0 +i) '(raised assertion make-polar +i))
(want "not a number, before the exact 0 magnitude rule: (make-polar 0 'a)" (mp 0 'a)
      '(raised assertion make-polar a))

(display (if (null? fails) #t (reverse fails)))
