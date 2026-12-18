;; expect: #t
;; The number syntax that string->number and read take (ledger R115, R117, R119): R6RS 4.2.1's <number> in its
;; rectangular forms, with goeteia's extension of a decimal point and an exponent in any radix.
;;
;; THE CONTRACT, as these rows state it (archive/goeteia-m66-2026-12-18.md, the ruling):
;;   A prefix is at most one radix (#b #o #d #x) and at most one exactness (#e #i), in either order, in either case.
;;   A real part or an imaginary part may be +inf.0, -inf.0 or +nan.0 (and -nan.0, which reads as +nan.0) in every
;;     radix; a complex number splits at a sign that does not follow an exponent marker.
;;   #e gives the exact value, #i the inexact one; #e on an infinity or a NaN gives #f from string->number, and read
;;     refuses it with &implementation-restriction.
;;   (string->number s radix): radix is an exact 2, 8, 10 or 16, else &assertion, who string->number, the radix as
;;     the first irritant; a prefix in s overrides it; a third argument is refused with &assertion.
;;   string->number answers #f for a text that is not a number; read makes such an unprefixed token a symbol, refuses
;;     a prefixed one with a lexical error, and refuses a zero denominator with a lexical error, as before.
;; Out of M66, so not here: polar notation (R120) and the mantissa width (R121).
;;
;; Every expected answer is Chez 10.1.0's (cells-r1/derive.out in the M66 archive), written as the number's text and
;; its exactness, except where the ruling departs from Chez: radix 3 and 36 are refused (Chez takes 2-36), and read
;; refuses "1/0" with a lexical error (Chez: &implementation-restriction); and an exact decimal beyond the exponent
;; limit (10^10000) is refused by string->number with &implementation-restriction, the text as the first irritant
;; (Chez: the exact integer).
;;
;; M67 (ledger R122) revised the three rows on an inexact decimal beyond the limit, which M66 refused: they now want
;; Chez's +inf.0 and 0.0, from read and from string->number alike (archive/goeteia-m67-2026-12-18.md). The M67 cell,
;; test/string-to-number-reads-mantissa-widths-and-far-exponents.ss, holds the rest of that path.
;; The texts are goeteia's own number->string texts, which equal Chez's for every value here
;; (probes/master-p1.out and master-p3.out).
;;
;; The CONTROL rows are answers that master 05adbb5 already gives and that must not change.
;;
;; ON THE TREE BEFORE THE CHANGE (05adbb5) every row but the CONTROL rows fails: string->number reads no prefix, no
;; non-finite part in a complex number and no exponent sign in an imaginary part, and takes no radix (the rows that
;; pass a radix go through apply, so each fails alone with a wrong number of arguments); read refuses prefixed
;; complex numbers and prefixed infinities with a lexical error and makes the decimal ones symbols.
;; ON M66'S TREE (0f6f68a) the three rows M67 revised fail, read with a lexical error and string->number with
;; &implementation-restriction, and every other row passes.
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
(define (try thunk)
  (guard (e (#t (list 'raised (kind e)
                      (and (who-condition? e) (condition-who e))
                      (and (irritants-condition? e)
                           (pair? (condition-irritants e))
                           (car (condition-irritants e))))))
    (thunk)))
;; one argument, the call written out
(define (s1 t) (try (lambda () (text (string->number t)))))
;; through apply, so a radix reaches the companion that takes any count
(define (s2 . args) (try (lambda () (text (apply string->number args)))))
;; read on a string port; a refusal is answered by its kind only
(define (rd t)
  (guard (e (#t (list 'raised (kind e))))
    (text (read (open-string-input-port t)))))

(want "s2n: prefix #x"
      (s1 "#x10")
      "16 exact")
(want "s2n: prefix #X"
      (s1 "#X10")
      "16 exact")
(want "s2n: prefix #b"
      (s1 "#b101")
      "5 exact")
(want "s2n: prefix #o"
      (s1 "#o17")
      "15 exact")
(want "s2n: prefix #d"
      (s1 "#d10")
      "10 exact")
(want "s2n: #e on a decimal"
      (s1 "#e1.5")
      "3/2 exact")
(want "s2n: #i on a ratio"
      (s1 "#i1/2")
      "0.5 inexact")
(want "s2n: #e then #x"
      (s1 "#e#x10")
      "16 exact")
(want "s2n: #x then #e"
      (s1 "#x#e10")
      "16 exact")
(want "s2n: #x then #i"
      (s1 "#x#i10")
      "16.0 inexact")
(want "s2n: #i then #x"
      (s1 "#i#x10")
      "16.0 inexact")
(want "s2n: a binary point, the extension"
      (s1 "#b1.1")
      "1.5 inexact")
(want "s2n: a hex point, the extension"
      (s1 "#x1.8")
      "1.5 inexact")
(want "s2n: in hex e is a digit"
      (s1 "#x1e2")
      "482 exact")
(want "s2n: #e on a small decimal"
      (s1 "#e1.2e-3")
      "3/2500 exact")
(want "s2n: a hex ratio"
      (s1 "#x-ff/10")
      "-255/16 exact")
(want "CONTROL s2n: a radix twice"
      (s1 "#x#x10")
      #f)
(want "CONTROL s2n: an exactness twice"
      (s1 "#e#i1")
      #f)
(want "CONTROL s2n: a lone radix"
      (s1 "#x")
      #f)
(want "CONTROL s2n: a lone exactness"
      (s1 "#e")
      #f)
(want "CONTROL s2n: a bad hex digit"
      (s1 "#xg")
      #f)
(want "CONTROL s2n: a bad binary digit"
      (s1 "#b2")
      #f)
(want "s2n: an infinite imaginary part"
      (s1 "1.0+inf.0i")
      "1.0+inf.0i inexact")
(want "s2n: both parts non-finite"
      (s1 "+inf.0+nan.0i")
      "+inf.0+nan.0i inexact")
(want "s2n: a pure imaginary +inf.0"
      (s1 "+inf.0i")
      "0.0+inf.0i inexact")
(want "s2n: a pure imaginary -inf.0"
      (s1 "-inf.0i")
      "0.0-inf.0i inexact")
(want "s2n: a pure imaginary +nan.0"
      (s1 "+nan.0i")
      "0.0+nan.0i inexact")
(want "s2n: an exact real part and an infinite imaginary one"
      (s1 "1-inf.0i")
      "1.0-inf.0i inexact")
(want "s2n: binary, an infinite imaginary part"
      (s1 "#b1+inf.0i")
      "1.0+inf.0i inexact")
(want "s2n: a hex infinity"
      (s1 "#x+inf.0")
      "+inf.0 inexact")
(want "s2n: a binary -nan.0"
      (s1 "#b-nan.0")
      "+nan.0 inexact")
(want "s2n: #i on an infinity"
      (s1 "#i+inf.0")
      "+inf.0 inexact")
(want "CONTROL s2n: #e on an infinity"
      (s1 "#e+inf.0")
      #f)
(want "CONTROL s2n: #e on a NaN"
      (s1 "#e+nan.0")
      #f)
(want "CONTROL s2n: #e on an infinite imaginary part"
      (s1 "#e1+inf.0i")
      #f)
(want "s2n: M65 radix 2, -0.0 imaginary"
      (s1 "#b#i11/10-0i")
      "1.5-0.0i inexact")
(want "s2n: M65 radix 2, -0.0"
      (s1 "#b#i-0")
      "-0.0 inexact")
(want "s2n: M65 radix 16, a complex"
      (s1 "#x#i3/2+5/2i")
      "1.5+2.5i inexact")
(want "s2n: M65 radix 2, an infinite imaginary part"
      (s1 "#b#i1+inf.0i")
      "1.0+inf.0i inexact")
(want "s2n: M65 radix 16, no part in digits"
      (s1 "#x+inf.0+nan.0i")
      "+inf.0+nan.0i inexact")
(want "s2n: an exponent sign inside the imaginary part"
      (s1 "1+2e-3i")
      "1.0+0.002i inexact")
(want "s2n: exponent signs in both parts"
      (s1 "1e-3+2e-3i")
      "0.001+0.002i inexact")
(want "CONTROL s2n: an exponent sign inside the real part"
      (s1 "1e+3+1i")
      "1000.0+1.0i inexact")
(want "CONTROL s2n: +i"
      (s1 "+i")
      "0+1i exact")
(want "CONTROL s2n: -i"
      (s1 "-i")
      "0-1i exact")
(want "CONTROL s2n: 1+i"
      (s1 "1+i")
      "1+1i exact")
(want "CONTROL s2n: 1-i"
      (s1 "1-i")
      "1-1i exact")
(want "s2n: a hex +i"
      (s1 "#x+i")
      "0+1i exact")
(want "CONTROL s2n: a decimal real and imaginary part"
      (s1 "1e-3+2i")
      "0.001+2.0i inexact")
(want "CONTROL s2n: a pure imaginary decimal"
      (s1 "-2.5i")
      "0.0-2.5i inexact")
(want "CONTROL s2n: -nan.0"
      (s1 "-nan.0")
      "+nan.0 inexact")
(want "s2n: #e on a complex"
      (s1 "#e1.5+2.5i")
      "3/2+5/2i exact")
(want "s2n: #i on a complex"
      (s1 "#i1/2+1/4i")
      "0.5+0.25i inexact")
(want "s2n: a hex complex"
      (s1 "#x1+2i")
      "1+2i exact")
(want "s2n: an octal complex"
      (s1 "#o-7-10i")
      "-7-8i exact")
(want "s2n: in hex the split comes after a digit e"
      (s1 "#x1e+2i")
      "30+2i exact")
(want "s2n: in hex s is an exponent marker"
      (s1 "#x1s2")
      "256.0 inexact")
(want "CONTROL s2n: an exponent within the limit"
      (s1 "1e400")
      "+inf.0 inexact")
(want "CONTROL s2n: a small exponent within the limit"
      (s1 "1e-400")
      "0.0 inexact")
(want "CONTROL s2n: 1/0"
      (s1 "1/0")
      #f)
(want "CONTROL s2n: #e1/0"
      (s1 "#e1/0")
      #f)
(want "CONTROL s2n: the empty text"
      (s1 "")
      #f)
(want "CONTROL s2n: a lone plus"
      (s1 "+")
      #f)
(want "CONTROL s2n: a lone minus"
      (s1 "-")
      #f)
(want "CONTROL s2n: a lone dot"
      (s1 ".")
      #f)
(want "CONTROL s2n: a lone hash"
      (s1 "#")
      #f)
(want "CONTROL s2n: a trailing sign"
      (s1 "1+")
      #f)
(want "CONTROL s2n: no i"
      (s1 "1+2")
      #f)
(want "CONTROL s2n: a bare i"
      (s1 "i")
      #f)
(want "CONTROL s2n: an unsigned imaginary part"
      (s1 "1i")
      #f)
(want "CONTROL s2n: something after the i"
      (s1 "1+2i3")
      #f)
(want "CONTROL s2n: inf.0 without a sign"
      (s1 "inf.0")
      #f)
(want "CONTROL s2n: +inf.1"
      (s1 "+inf.1")
      #f)
(want "CONTROL s2n: +inf.0.0"
      (s1 "+inf.0.0")
      #f)
(want "s2n with a radix: radix 16"
      (s2 "ff" 16)
      "255 exact")
(want "s2n with a radix: radix 2"
      (s2 "101" 2)
      "5 exact")
(want "s2n with a radix: a prefix overrides the radix"
      (s2 "#b101" 16)
      "5 exact")
(want "s2n with a radix: radix 10"
      (s2 "10" 10)
      "10 exact")
(want "s2n with a radix: a digit outside radix 2"
      (s2 "1.5" 2)
      #f)
(want "s2n with a radix: a point in radix 2"
      (s2 "1.1" 2)
      "1.5 inexact")
(want "s2n with a radix: hex digits in radix 10"
      (s2 "ff" 10)
      #f)
(want "s2n with a radix: a complex in radix 16"
      (s2 "1+fi" 16)
      "1+15i exact")
(want "s2n with a radix: an infinity in radix 8"
      (s2 "+inf.0" 8)
      "+inf.0 inexact")
(want "s2n with a radix: radix 3 is refused"
      (s2 "10" 3)
      (list 'raised 'assertion 'string->number 3))
(want "s2n with a radix: radix 36 is refused"
      (s2 "z" 36)
      (list 'raised 'assertion 'string->number 36))
(want "s2n with a radix: radix 16.0 is refused"
      (s2 "10" 16.0)
      (list 'raised 'assertion 'string->number 16.0))
(want "s2n with a radix: a symbol radix is refused"
      (s2 "10" 'x)
      (list 'raised 'assertion 'string->number 'x))
(want "CONTROL s2n through apply, one argument"
      (s2 "10")
      "10 exact")
(want "s2n through apply, one argument with a prefix"
      (s2 "#x10")
      "16 exact")
(want "s2n through apply, a third argument is refused"
      (s2 "10" 10 1)
      (list 'raised 'assertion 'string->number 3))
(want "s2n through map with a radix"
      (try (lambda () (map text (map string->number (list "ff" "101") (list 16 2)))))
      (list "255 exact" "5 exact"))
(want "read: a hex complex"
      (rd "#x1+2i")
      "1+2i exact")
(want "read: an infinite imaginary part"
      (rd "1.0+inf.0i")
      "1.0+inf.0i inexact")
(want "read: a pure imaginary +inf.0"
      (rd "+inf.0i")
      "0.0+inf.0i inexact")
(want "read: a binary infinity"
      (rd "#b+inf.0")
      "+inf.0 inexact")
(want "read: an exponent sign inside the imaginary part"
      (rd "1+2e-3i")
      "1.0+0.002i inexact")
(want "read: M65 radix 2, -0.0 imaginary"
      (rd "#b#i11/10-0i")
      "1.5-0.0i inexact")
(want "read: a hex +i"
      (rd "#x+i")
      "0+1i exact")
(want "read: #e on an infinity is refused"
      (rd "#e+inf.0")
      '(raised restriction))
(want "read: #e on an infinite imaginary part is refused"
      (rd "#e1+inf.0i")
      '(raised restriction))
(want "CONTROL read: #e on a decimal"
      (rd "#e1.5")
      "3/2 exact")
(want "CONTROL read: prefix #x"
      (rd "#x10")
      "16 exact")
(want "CONTROL read: a radix twice"
      (rd "#x#x10")
      '(raised lexical))
(want "CONTROL read: a bad binary digit"
      (rd "#b2")
      '(raised lexical))
(want "CONTROL read: 1/0"
      (rd "1/0")
      '(raised lexical))
(want "CONTROL read: a trailing sign"
      (rd "1+")
      (string->symbol "1+"))
(want "CONTROL read: +inf.1"
      (rd "+inf.1")
      (string->symbol "+inf.1"))
(want "CONTROL read: a bare i"
      (rd "i")
      (string->symbol "i"))
(want "read: in hex the split comes after a digit e"
      (rd "#x1e+2i")
      "30+2i exact")
(want "CONTROL read: in hex s is an exponent marker"
      (rd "#x1s2")
      "256.0 inexact")
(want "read: an exponent beyond the limit is +inf.0, since M67"
      (rd "1e99999")
      "+inf.0 inexact")
(want "s2n: an exponent beyond the limit is +inf.0, since M67"
      (s1 "1e99999")
      "+inf.0 inexact")
(want "s2n: a small exponent beyond the limit is 0.0, since M67"
      (s1 "1e-99999")
      "0.0 inexact")
(want "s2n: an exact exponent beyond the limit is refused"
      (s1 "#e1e99999")
      (list 'raised 'restriction 'string->number "#e1e99999"))
(want "s2n: #e on a big exponent"
      (s1 "#e1e400")
      (string-append "1" (make-string 400 #\0) " exact"))

(display (if (null? fails) #t (reverse fails)))
