;; expect: #t
;; Polar notation (ledger R120), through string->number and through read on a string port, at run time, so stage0
;; and stage1 compile the same source.  make-polar's own rows are in make-polar-is-bound-with-exact-zero-rules.ss;
;; the literals the two compilers must read alike are in polar-literals-read-alike-on-both-hosts.ss.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m68-2026-12-18.md):
;;   <real R> @ <real R>, with exactly one @ and each side a real as the recognizer reads one today, is a number, in
;;     every radix and under every prefix.  Any other text with an @ is not a number and reads as it does today.
;;   Exactness applies to each part before the two are combined, as in Chez: "#e1@0.0" is 1, "#i1@0" is
;;     (make-polar 1.0 0.0).
;;   The value is make-polar's: an exact 0 angle gives the magnitude itself, an exact 0 magnitude gives exact 0, and
;;     otherwise m cos a + m sin a i, with goeteia's own cos and sin.
;;   #e that cannot hold the result ("#e1@2"), or #e on an infinite part, answers #f from string->number and
;;     &implementation-restriction from read.  A part's own refusal refuses the whole, as in the rectangular branch.
;;   A symbol whose text looks like a polar number is still written escaped, and reads back as itself.
;;
;; Every literal expected answer is Chez 10.1.0's (cells-r1/probes/p-texts.chez.out in the M68 archive), except:
;;   a general angle, whose expected value is computed here from goeteia's own cos and sin (pol), since goeteia's
;;     trigonometry is not libm's (docs/limits.md, "Trigonometric accuracy"; ledger R125, R131);
;;   the refusals where goeteia's mapping departs from Chez's, which follow the rectangular branch's answers on master
;;     (a zero denominator is a lexical error to read; the width limit and #e past the exponent limit are
;;     &implementation-restriction from string->number, naming the whole text).
;;
;; The CONTROL rows are answers that master 7938e6a already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (7938e6a) every row but the CONTROL rows fails: string->number answers #f for every
;; polar text, and read makes it a symbol or a lexical error.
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
  (if (number? x)
      (string-append (number->string x) (if (exact? x) " exact" " inexact"))
      x))
(define (s1 t)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (car (condition-irritants e))))))
    (text (string->number t))))
(define (rd t)
  (guard (e (#t (list 'raised (kind e))))
    (let ((x (read (open-string-input-port t))))
      (if (symbol? x) (list 'symbol (symbol->string x)) (text x)))))
;; goeteia's own m cos a + m sin a i, for a general angle
(define (pol m a)
  (text (make-rectangular (* m (cos a)) (* m (sin a)))))
;; how write prints the symbol with this text, and whether that reads back as the same symbol
(define (wr t)
  (let* ((s (string->symbol t))
         (w (call-with-string-output-port (lambda (p) (write s p))))
         (back (guard (e (#t 'raised)) (read (open-string-input-port w)))))
    (list w (if (symbol? back) (if (eq? back s) 'same-symbol 'other-symbol) back))))

(want "s2n: an exact 0 angle gives the magnitude itself: 1@0"
      (s1 "1@0")
      "1 exact")
(want "read: an exact 0 angle gives the magnitude itself: 1@0"
      (rd "1@0")
      "1 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: -1@0"
      (s1 "-1@0")
      "-1 exact")
(want "read: an exact 0 angle gives the magnitude itself: -1@0"
      (rd "-1@0")
      "-1 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: 1.0@0"
      (s1 "1.0@0")
      "1.0 inexact")
(want "read: an exact 0 angle gives the magnitude itself: 1.0@0"
      (rd "1.0@0")
      "1.0 inexact")
(want "s2n: an exact 0 angle gives the magnitude itself: 1/2@0"
      (s1 "1/2@0")
      "1/2 exact")
(want "read: an exact 0 angle gives the magnitude itself: 1/2@0"
      (rd "1/2@0")
      "1/2 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: #x10@0"
      (s1 "#x10@0")
      "16 exact")
(want "read: an exact 0 angle gives the magnitude itself: #x10@0"
      (rd "#x10@0")
      "16 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: +inf.0@0"
      (s1 "+inf.0@0")
      "+inf.0 inexact")
(want "read: an exact 0 angle gives the magnitude itself: +inf.0@0"
      (rd "+inf.0@0")
      "+inf.0 inexact")
(want "s2n: an exact 0 angle gives the magnitude itself: -inf.0@0"
      (s1 "-inf.0@0")
      "-inf.0 inexact")
(want "read: an exact 0 angle gives the magnitude itself: -inf.0@0"
      (rd "-inf.0@0")
      "-inf.0 inexact")
(want "s2n: an exact 0 angle gives the magnitude itself: +nan.0@0"
      (s1 "+nan.0@0")
      "+nan.0 inexact")
(want "read: an exact 0 angle gives the magnitude itself: +nan.0@0"
      (rd "+nan.0@0")
      "+nan.0 inexact")
(want "s2n: an exact 0 angle gives the magnitude itself: 1.5|53@0"
      (s1 "1.5|53@0")
      "1.5 inexact")
(want "read: an exact 0 angle gives the magnitude itself: 1.5|53@0"
      (rd "1.5|53@0")
      "1.5 inexact")
(want "s2n: an exact 0 angle gives the magnitude itself: 1@-0"
      (s1 "1@-0")
      "1 exact")
(want "read: an exact 0 angle gives the magnitude itself: 1@-0"
      (rd "1@-0")
      "1 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: #e1@0"
      (s1 "#e1@0")
      "1 exact")
(want "read: an exact 0 angle gives the magnitude itself: #e1@0"
      (rd "#e1@0")
      "1 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: #e1@0.0"
      (s1 "#e1@0.0")
      "1 exact")
(want "read: an exact 0 angle gives the magnitude itself: #e1@0.0"
      (rd "#e1@0.0")
      "1 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: #e1.5@0"
      (s1 "#e1.5@0")
      "3/2 exact")
(want "read: an exact 0 angle gives the magnitude itself: #e1.5@0"
      (rd "#e1.5@0")
      "3/2 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: #e1.5|53@0"
      (s1 "#e1.5|53@0")
      "3/2 exact")
(want "read: an exact 0 angle gives the magnitude itself: #e1.5|53@0"
      (rd "#e1.5|53@0")
      "3/2 exact")
(want "s2n: an exact 0 angle gives the magnitude itself: 1e99999@0"
      (s1 "1e99999@0")
      "+inf.0 inexact")
(want "read: an exact 0 angle gives the magnitude itself: 1e99999@0"
      (rd "1e99999@0")
      "+inf.0 inexact")
(want "s2n: an exact 0 magnitude gives exact 0: 0@2"
      (s1 "0@2")
      "0 exact")
(want "read: an exact 0 magnitude gives exact 0: 0@2"
      (rd "0@2")
      "0 exact")
(want "s2n: an exact 0 magnitude gives exact 0: 0@2.0"
      (s1 "0@2.0")
      "0 exact")
(want "read: an exact 0 magnitude gives exact 0: 0@2.0"
      (rd "0@2.0")
      "0 exact")
(want "s2n: an exact 0 magnitude gives exact 0: 0@+inf.0"
      (s1 "0@+inf.0")
      "0 exact")
(want "read: an exact 0 magnitude gives exact 0: 0@+inf.0"
      (rd "0@+inf.0")
      "0 exact")
(want "s2n: an exact 0 magnitude gives exact 0: 0@+nan.0"
      (s1 "0@+nan.0")
      "0 exact")
(want "read: an exact 0 magnitude gives exact 0: 0@+nan.0"
      (rd "0@+nan.0")
      "0 exact")
(want "s2n: an exact 0 magnitude gives exact 0: -0@2"
      (s1 "-0@2")
      "0 exact")
(want "read: an exact 0 magnitude gives exact 0: -0@2"
      (rd "-0@2")
      "0 exact")
(want "s2n: an exact 0 magnitude gives exact 0: #e0@2"
      (s1 "#e0@2")
      "0 exact")
(want "read: an exact 0 magnitude gives exact 0: #e0@2"
      (rd "#e0@2")
      "0 exact")
(want "s2n: an exact 0 magnitude gives exact 0: 0@-1.5"
      (s1 "0@-1.5")
      "0 exact")
(want "read: an exact 0 magnitude gives exact 0: 0@-1.5"
      (rd "0@-1.5")
      "0 exact")
(want "s2n: an infinite or NaN angle gives NaN parts: 1@+inf.0"
      (s1 "1@+inf.0")
      "+nan.0+nan.0i inexact")
(want "read: an infinite or NaN angle gives NaN parts: 1@+inf.0"
      (rd "1@+inf.0")
      "+nan.0+nan.0i inexact")
(want "s2n: an infinite or NaN angle gives NaN parts: 1@-inf.0"
      (s1 "1@-inf.0")
      "+nan.0+nan.0i inexact")
(want "read: an infinite or NaN angle gives NaN parts: 1@-inf.0"
      (rd "1@-inf.0")
      "+nan.0+nan.0i inexact")
(want "s2n: an infinite or NaN angle gives NaN parts: 1@+nan.0"
      (s1 "1@+nan.0")
      "+nan.0+nan.0i inexact")
(want "read: an infinite or NaN angle gives NaN parts: 1@+nan.0"
      (rd "1@+nan.0")
      "+nan.0+nan.0i inexact")
(want "s2n: an infinite or NaN angle gives NaN parts: 1@1e99999"
      (s1 "1@1e99999")
      "+nan.0+nan.0i inexact")
(want "read: an infinite or NaN angle gives NaN parts: 1@1e99999"
      (rd "1@1e99999")
      "+nan.0+nan.0i inexact")
(want "s2n: an infinite or NaN angle gives NaN parts: -1@+inf.0"
      (s1 "-1@+inf.0")
      "+nan.0+nan.0i inexact")
(want "read: an infinite or NaN angle gives NaN parts: -1@+inf.0"
      (rd "-1@+inf.0")
      "+nan.0+nan.0i inexact")
(want "s2n: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: +inf.0@1"
      (s1 "+inf.0@1")
      "+inf.0+inf.0i inexact")
(want "read: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: +inf.0@1"
      (rd "+inf.0@1")
      "+inf.0+inf.0i inexact")
(want "s2n: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: -inf.0@1"
      (s1 "-inf.0@1")
      "-inf.0-inf.0i inexact")
(want "read: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: -inf.0@1"
      (rd "-inf.0@1")
      "-inf.0-inf.0i inexact")
(want "s2n: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: 1e99999@2"
      (s1 "1e99999@2")
      "-inf.0+inf.0i inexact")
(want "read: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: 1e99999@2"
      (rd "1e99999@2")
      "-inf.0+inf.0i inexact")
(want "s2n: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: +inf.0@0.0"
      (s1 "+inf.0@0.0")
      "+inf.0+nan.0i inexact")
(want "read: an infinite magnitude: only the signs of cos and sin count, and goeteia's agree with libm's at these angles: +inf.0@0.0"
      (rd "+inf.0@0.0")
      "+inf.0+nan.0i inexact")
(want "CONTROL s2n: #e that cannot hold the result, or #e on an infinite part, is refused: #e1@2"
      (s1 "#e1@2")
      #f)
(want "read: #e that cannot hold the result, or #e on an infinite part, is refused: #e1@2"
      (rd "#e1@2")
      '(raised restriction))
(want "CONTROL s2n: #e that cannot hold the result, or #e on an infinite part, is refused: #e1@+inf.0"
      (s1 "#e1@+inf.0")
      #f)
(want "read: #e that cannot hold the result, or #e on an infinite part, is refused: #e1@+inf.0"
      (rd "#e1@+inf.0")
      '(raised restriction))
(want "CONTROL s2n: #e that cannot hold the result, or #e on an infinite part, is refused: #e+inf.0@0"
      (s1 "#e+inf.0@0")
      #f)
(want "read: #e that cannot hold the result, or #e on an infinite part, is refused: #e+inf.0@0"
      (rd "#e+inf.0@0")
      '(raised restriction))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@2i"
      (s1 "1@2i")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@2i"
      (rd "1@2i")
      '(symbol "1@2i"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@"
      (s1 "1@")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@"
      (rd "1@")
      '(symbol "1@"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: @1"
      (s1 "@1")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: @1"
      (rd "@1")
      '(symbol "@1"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@2@3"
      (s1 "1@2@3")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@2@3"
      (rd "1@2@3")
      '(symbol "1@2@3"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@2+3i"
      (s1 "1@2+3i")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@2+3i"
      (rd "1@2+3i")
      '(symbol "1@2+3i"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1+2i@3"
      (s1 "1+2i@3")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1+2i@3"
      (rd "1+2i@3")
      '(symbol "1+2i@3"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1+1@2i"
      (s1 "1+1@2i")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1+1@2i"
      (rd "1+1@2i")
      '(symbol "1+1@2i"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@+2i"
      (s1 "1@+2i")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@+2i"
      (rd "1@+2i")
      '(symbol "1@+2i"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: #e1@2i"
      (s1 "#e1@2i")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: #e1@2i"
      (rd "#e1@2i")
      '(raised lexical))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: #x1@#x2"
      (s1 "#x1@#x2")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: #x1@#x2"
      (rd "#x1@#x2")
      '(raised lexical))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: a@b"
      (s1 "a@b")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: a@b"
      (rd "a@b")
      '(symbol "a@b"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@a"
      (s1 "1@a")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: 1@a"
      (rd "1@a")
      '(symbol "1@a"))
(want "CONTROL s2n: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: @"
      (s1 "@")
      #f)
(want "CONTROL read: not a number: no polar part in a rectangular text and no rectangular part in a polar one; one @; real sides: @"
      (rd "@")
      '(symbol "@"))
(want "CONTROL s2n: the rectangular branch, unchanged: #e+inf.0+1i"
      (s1 "#e+inf.0+1i")
      #f)
(want "CONTROL read: the rectangular branch, unchanged: #e+inf.0+1i"
      (rd "#e+inf.0+1i")
      '(raised restriction))
(want "s2n: a general angle, from goeteia's own cos and sin: 1@2"
      (s1 "1@2")
      (pol 1 2))
(want "read: a general angle, from goeteia's own cos and sin: 1@2"
      (rd "1@2")
      (pol 1 2))
(want "s2n: a general angle, from goeteia's own cos and sin: -1@2"
      (s1 "-1@2")
      (pol -1 2))
(want "read: a general angle, from goeteia's own cos and sin: -1@2"
      (rd "-1@2")
      (pol -1 2))
(want "s2n: a general angle, from goeteia's own cos and sin: 1@0.0"
      (s1 "1@0.0")
      (pol 1 0.0))
(want "read: a general angle, from goeteia's own cos and sin: 1@0.0"
      (rd "1@0.0")
      (pol 1 0.0))
(want "s2n: a general angle, from goeteia's own cos and sin: 1@-0.0"
      (s1 "1@-0.0")
      (pol 1 -0.0))
(want "read: a general angle, from goeteia's own cos and sin: 1@-0.0"
      (rd "1@-0.0")
      (pol 1 -0.0))
(want "s2n: a general angle, from goeteia's own cos and sin: 0.0@2"
      (s1 "0.0@2")
      (pol 0.0 2))
(want "read: a general angle, from goeteia's own cos and sin: 0.0@2"
      (rd "0.0@2")
      (pol 0.0 2))
(want "s2n: a general angle, from goeteia's own cos and sin: 1.5|53@2"
      (s1 "1.5|53@2")
      (pol 1.5 2))
(want "read: a general angle, from goeteia's own cos and sin: 1.5|53@2"
      (rd "1.5|53@2")
      (pol 1.5 2))
(want "s2n: a general angle, from goeteia's own cos and sin: 1@2.5|53"
      (s1 "1@2.5|53")
      (pol 1 2.5))
(want "read: a general angle, from goeteia's own cos and sin: 1@2.5|53"
      (rd "1@2.5|53")
      (pol 1 2.5))
(want "s2n: a general angle, from goeteia's own cos and sin: #b1@1"
      (s1 "#b1@1")
      (pol 1 1))
(want "read: a general angle, from goeteia's own cos and sin: #b1@1"
      (rd "#b1@1")
      (pol 1 1))
(want "s2n: a general angle, from goeteia's own cos and sin: 1/2@1/3"
      (s1 "1/2@1/3")
      (pol 1/2 1/3))
(want "read: a general angle, from goeteia's own cos and sin: 1/2@1/3"
      (rd "1/2@1/3")
      (pol 1/2 1/3))
(want "s2n: a general angle, from goeteia's own cos and sin: 2@0.0"
      (s1 "2@0.0")
      (pol 2 0.0))
(want "read: a general angle, from goeteia's own cos and sin: 2@0.0"
      (rd "2@0.0")
      (pol 2 0.0))
(want "s2n: a general angle, from goeteia's own cos and sin: #i1@0"
      (s1 "#i1@0")
      (pol 1.0 0.0))
(want "read: a general angle, from goeteia's own cos and sin: #i1@0"
      (rd "#i1@0")
      (pol 1.0 0.0))
(want "CONTROL s2n: a zero denominator refuses the whole, as in the rectangular branch (read: lexical, as for 1/0+1i): 1/0@1"
      (s1 "1/0@1")
      #f)
(want "read: a zero denominator refuses the whole, as in the rectangular branch (read: lexical, as for 1/0+1i): 1/0@1"
      (rd "1/0@1")
      '(raised lexical))
(want "CONTROL s2n: a zero denominator refuses the whole, as in the rectangular branch (read: lexical, as for 1/0+1i): 1@1/0"
      (s1 "1@1/0")
      #f)
(want "read: a zero denominator refuses the whole, as in the rectangular branch (read: lexical, as for 1/0+1i): 1@1/0"
      (rd "1@1/0")
      '(raised lexical))
(want "s2n: #e past the exponent limit is refused, as for #e1e99999+1i: #e1e99999@0"
      (s1 "#e1e99999@0")
      '(raised restriction string->number "#e1e99999@0"))
(want "CONTROL read: #e past the exponent limit is refused, as for #e1e99999+1i: #e1e99999@0"
      (rd "#e1e99999@0")
      '(raised lexical))
(want "s2n: the width limit refuses the whole, as for 1+0.1|10001i: 1@0.1|10001"
      (s1 "1@0.1|10001")
      '(raised restriction string->number "1@0.1|10001"))
(want "CONTROL read: the width limit refuses the whole, as for 1+0.1|10001i: 1@0.1|10001"
      (rd "1@0.1|10001")
      '(raised lexical))
(want "CONTROL s2n: the rectangular branch, unchanged: a zero denominator: 1/0+1i"
      (s1 "1/0+1i")
      #f)
(want "CONTROL read: the rectangular branch, unchanged: a zero denominator: 1/0+1i"
      (rd "1/0+1i")
      '(raised lexical))
(want "CONTROL write: the symbol 1@2 is written escaped and reads back as itself"
      (wr "1@2")
      '("\\x31;@2" same-symbol))
(want "CONTROL write: the symbol +1@2 is written escaped and reads back as itself"
      (wr "+1@2")
      '("\\x2B;1@2" same-symbol))
(want "CONTROL write: the symbol -1@2 is written escaped and reads back as itself"
      (wr "-1@2")
      '("\\x2D;1@2" same-symbol))
(want "CONTROL write: the symbol +inf.0@1 is written escaped and reads back as itself"
      (wr "+inf.0@1")
      '("\\x2B;inf.0@1" same-symbol))
(want "CONTROL write: the symbol 1@0 is written escaped and reads back as itself"
      (wr "1@0")
      '("\\x31;@0" same-symbol))
(want "CONTROL write: the symbol #e1@0 is written escaped and reads back as itself"
      (wr "#e1@0")
      '("\\x23;e1@0" same-symbol))
(want "CONTROL write: the symbol .5@1 is written escaped and reads back as itself"
      (wr ".5@1")
      '("\\x2E;5@1" same-symbol))
(want "CONTROL write: the symbol +i@1 is written escaped and reads back as itself"
      (wr "+i@1")
      '("\\x2B;i@1" same-symbol))
(want "CONTROL write: the symbol 1@+inf.0 is written escaped and reads back as itself"
      (wr "1@+inf.0")
      '("\\x31;@+inf.0" same-symbol))
(want "CONTROL write: the symbol +nan.0@0 is written escaped and reads back as itself"
      (wr "+nan.0@0")
      '("\\x2B;nan.0@0" same-symbol))
(want "CONTROL write: the symbol 1.5|53@2 is written escaped and reads back as itself"
      (wr "1.5|53@2")
      '("\\x31;.5\\x7C;53@2" same-symbol))
(want "CONTROL write: the symbol 0@2 is written escaped and reads back as itself"
      (wr "0@2")
      '("\\x30;@2" same-symbol))

(display (if (null? fails) #t (reverse fails)))
